use crate::{
    auth, deep_link,
    gui::{self, system_tray},
    logging::{self, FileCount},
    service,
    settings::{
        AdvancedSettings, AdvancedSettingsPatch, ControlPlane, DeveloperSettings,
        DeveloperSettingsViewModel, GeneralSettings, MdmSettings, SignInSettings,
    },
    updates, uptime,
    view::{ClientSettingsForm, SessionViewModel},
};
use anyhow::{Context, ErrorExt as _, Result, anyhow, bail};
use client_ipc::{self as ipc, SocketId};
use client_shared::ConnectedAs;
use connlib_model::{ResourceId, ResourceView, Site};
use futures::{
    FutureExt, SinkExt, StreamExt,
    stream::{self, BoxStream},
};
use logging::FilterReloadHandle;
use secrecy::{ExposeSecret as _, SecretString};
use std::{
    ops::ControlFlow,
    path::{Path, PathBuf},
    pin::Pin,
    task::Poll,
    time::Duration,
};
use tokio::sync::{mpsc, oneshot};
use tokio_stream::wrappers::ReceiverStream;
use url::Url;

mod ran_before;

/// How long to wait for the tunnel service to confirm a graceful disconnect when quitting before we quit anyway.
const QUIT_TIMEOUT: Duration = Duration::from_secs(5);

pub struct Controller<I: GuiIntegration> {
    general_settings: GeneralSettings,
    developer_settings: DeveloperSettings,
    mdm_settings: MdmSettings,
    advanced_settings: AdvancedSettings,
    /// Path of the legacy user-writable `advanced_settings.json`. The
    /// authoritative file now lives in the protected service-side location;
    /// this one is migrated and deleted on first connection.
    // TODO: remove once all clients have migrated.
    legacy_advanced_settings_path: PathBuf,
    // Sign-in state with the portal / deep links
    auth: auth::Auth,
    clear_logs_callback: Option<oneshot::Sender<Result<(), String>>>,
    x509: Result<Option<x509_keystore::ParsedCertificate>, x509_keystore::Error>,
    ipc_client: ipc::ClientWrite<service::ClientMsg>,
    ipc_rx: ipc::ClientRead<service::ServerMsg>,
    integration: I,
    log_filter_reloader: FilterReloadHandle,
    /// The release the Tunnel service last offered.
    release: Option<updates::Release>,
    ctrl_rx: ReceiverStream<ControllerRequest>,
    status: Status,
    /// Who the portal said we are in the current session's `init`.
    connected_as: Option<ConnectedAs>,
    quit_timeout: Option<Pin<Box<tokio::time::Sleep>>>,
    telemetry_allowed: bool,
    uptime: uptime::Tracker,

    gui_ipc_clients: BoxStream<
        'static,
        Result<(
            ipc::ServerRead<gui_ipc_msg::ClientMsg>,
            ipc::ServerWrite<Result<gui_ipc_msg::ServerMsg, gui_ipc_msg::ServerError>>,
        )>,
    >,
    /// CLIs whose `Connect` is answered once the session is up or has failed.
    pending_connect_replies:
        Vec<ipc::ServerWrite<Result<gui_ipc_msg::ServerMsg, gui_ipc_msg::ServerError>>>,
    /// A CLI credential awaiting portal acceptance, leaving Auth's prior state
    /// intact if the candidate is rejected.
    unconfirmed_credential: Option<auth::Credential>,
}

pub trait GuiIntegration {
    fn notify_session_changed(&self, session: &SessionViewModel) -> Result<()>;
    fn notify_settings_changed(
        &self,
        mdm_settings: MdmSettings,
        general_settings: GeneralSettings,
        advanced_settings: AdvancedSettings,
        signed_in_with: Option<SignInSettings>,
    ) -> Result<()>;
    fn notify_developer_settings_changed(&self, settings: DeveloperSettingsViewModel)
    -> Result<()>;
    fn notify_logs_recounted(&self, file_count: &FileCount) -> Result<()>;
    fn notify_device_trust_changed(
        &self,
        certificate: Option<&x509_keystore::ParsedCertificate>,
    ) -> Result<()>;

    /// Also opens non-URLs
    fn open_url<P: AsRef<str>>(&self, url: P) -> Result<()>;

    fn set_tray_icon(&mut self, icon: system_tray::Icon);
    fn set_tray_menu(&mut self, app_state: system_tray::AppState);
    fn open_tray_menu(&self) -> Result<()>;
    fn close_tray_menu(&self) -> Result<()>;
    fn show_notification(&self, title: impl Into<String>, body: impl Into<String>) -> Result<()>;

    /// Shows a notification about a new release.
    fn show_update_notification(&self, release: updates::Release) -> Result<()>;

    /// Starts `firezone-update-progress.exe` to show the progress of installing `version`.
    fn show_update_progress(&self, version: Option<&semver::Version>) -> Result<()>;

    fn is_installer_running(&self) -> bool;

    fn save_general_settings(&self, settings: &GeneralSettings)
    -> impl Future<Output = Result<()>>;
    fn save_developer_settings(
        &self,
        settings: DeveloperSettings,
    ) -> impl Future<Output = Result<()>>;

    fn set_window_visible(&self, visible: bool) -> Result<()>;
    fn show_overview_page(&self, session: &SessionViewModel) -> Result<()>;
    fn show_settings_page(
        &self,
        mdm_settings: MdmSettings,
        general_settings: GeneralSettings,
        settings: AdvancedSettings,
        signed_in_with: Option<SignInSettings>,
    ) -> Result<()>;
    fn show_about_page(&self) -> Result<()>;
}

#[derive(strum::Display)]
pub enum ControllerRequest {
    ApplyClientSettings(Box<ClientSettingsForm>),
    ResetClientSettings,
    ApplyLogFilter(String),
    /// Clear the GUI's logs and await the Tunnel service to clear its logs
    ClearLogs(oneshot::Sender<Result<(), String>>),
    /// The same as the arguments to `client::logging::export_logs_to`
    ExportLogs {
        path: PathBuf,
        stem: PathBuf,
    },
    Fail(Failure),
    OpenTrayMenu,
    CloseTrayMenu,
    SignIn,
    SignOut,
    UpdateState,
    SystemTrayMenu(system_tray::Event),
    ResetConnlib,
    SetDeveloperSettingsUnlocked(bool),
    SetForceRelayedConnections(bool),
}

// The failure flags are all mutually exclusive
// TODO: I can't figure out from the `clap` docs how to do this:
// `app --fail-on-purpose crash-in-wintun-worker`
// So the failure should be an `Option<Enum>` but _not_ a subcommand.
// You can only have one subcommand per container, I've tried
#[derive(Debug)]
pub enum Failure {
    Crash,
    Error,
    Panic,
}

#[derive(derive_more::Debug, Default)]
pub enum Status {
    /// Firezone is disconnected.
    #[default]
    Disconnected,
    Quitting, // The user asked to quit and we're waiting for the tunnel daemon to gracefully disconnect so we can flush telemetry.
    /// Firezone is ready to use.
    TunnelReady {
        #[debug(skip)]
        resources: Vec<ResourceView>,
    },
    /// Firezone is signing in to the Portal.
    WaitingForPortal,
    /// Firezone has connected to the Portal and is raising the tunnel.
    WaitingForTunnel,
}

impl Status {
    /// True if we should react to `OnUpdateResources`
    fn needs_resource_updates(&self) -> bool {
        match self {
            Status::Disconnected | Status::Quitting | Status::WaitingForPortal => false,
            Status::TunnelReady { .. } | Status::WaitingForTunnel => true,
        }
    }
}

enum EventloopTick {
    IpcMsg(Option<Result<service::ServerMsg>>),
    ControllerRequest(Option<ControllerRequest>),
    NewInstanceLaunched(
        Option<
            Result<(
                ipc::ServerRead<gui_ipc_msg::ClientMsg>,
                ipc::ServerWrite<Result<gui_ipc_msg::ServerMsg, gui_ipc_msg::ServerError>>,
            )>,
        >,
    ),
    QuitTimeoutElapsed,
}

/// When the reply to a GUI IPC message is sent.
enum GuiIpcReply {
    Now(Result<gui_ipc_msg::ServerMsg, gui_ipc_msg::ServerError>),
    /// Once the session reaches [`Status::TunnelReady`] or gives up.
    WhenConnected,
}

#[derive(Debug, thiserror::Error)]
#[error("Failed to receive hello: {0:#}")]
pub struct FailedToReceiveHello(anyhow::Error);

impl<I: GuiIntegration> Controller<I> {
    pub(crate) async fn start(
        socket: SocketId,
        integration: I,
        ctrl_rx: mpsc::Receiver<ControllerRequest>,
        general_settings: GeneralSettings,
        developer_settings: DeveloperSettings,
        legacy_advanced_settings_path: PathBuf,
        log_filter_reloader: FilterReloadHandle,
        telemetry_allowed: bool,
        gui_ipc: ipc::Server,
    ) -> Result<()> {
        tracing::debug!("Starting new instance of `Controller`");

        let (mut ipc_rx, mut ipc_client) = connect_to_tunnel_service(socket).await?;

        let (firezone_id, advanced_settings, mdm_settings, x509, update_ready) =
            receive_hello(&mut ipc_rx)
                .await
                .map_err(FailedToReceiveHello)?;

        // The GUI bootstraps logging with a default filter before connecting;
        // now that the authoritative settings have arrived, apply the effective
        // filter (MDM policy wins over the stored value; `RUST_LOG` wins overall).
        let effective_log_filter = std::env::var("RUST_LOG")
            .ok()
            .or_else(|| mdm_settings.log_filter.clone())
            .unwrap_or_else(|| advanced_settings.log_filter.clone());
        if let Err(e) = log_filter_reloader.reload(&effective_log_filter) {
            tracing::debug!("Failed to apply log filter after `Hello`: {e:#}");
        }

        if let Some(start_on_login) = mdm_settings.start_on_login
            && let Err(e) = gui::set_autostart(start_on_login).await
        {
            tracing::warn!("Failed to apply start-on-login policy: {e:#}");
        }

        telemetry::set_firezone_id(firezone_id);

        let migration_sent =
            match try_migrate_advanced_settings(&legacy_advanced_settings_path, &mut ipc_client)
                .await
            {
                Ok(sent) => sent,
                Err(e) => {
                    tracing::warn!("Failed to migrate advanced settings to service: {e:#}");
                    false
                }
            };

        let migration_response = if migration_sent {
            let response = tokio::time::timeout(Duration::from_secs(5), ipc_rx.next())
                .await
                .context("Timed out waiting for legacy settings migration")?
                .context("Tunnel service disconnected during legacy settings migration")??;
            anyhow::ensure!(
                matches!(response, service::ServerMsg::AdvancedSettingsApplied(_)),
                "Expected settings migration response"
            );
            Some(response)
        } else {
            None
        };
        let advanced_settings = match &migration_response {
            Some(service::ServerMsg::AdvancedSettingsApplied(Ok(settings))) => settings.clone(),
            _ => advanced_settings,
        };
        let auth = auth::Auth::new(Self::configured_sign_in_settings(
            &mdm_settings,
            &general_settings,
            &advanced_settings,
        ))?;

        let mut controller = Controller {
            general_settings,
            developer_settings,
            mdm_settings,
            advanced_settings,
            legacy_advanced_settings_path,
            auth,
            clear_logs_callback: None,
            x509,
            ipc_client,
            ipc_rx,
            integration,
            log_filter_reloader,
            release: None,
            ctrl_rx: ReceiverStream::new(ctrl_rx),
            status: Default::default(),
            connected_as: None,
            quit_timeout: None,
            telemetry_allowed,
            uptime: Default::default(),
            gui_ipc_clients: stream::unfold(gui_ipc, |mut gui_ipc| async move {
                let result = gui_ipc
                    .next_client_split()
                    .await
                    .map(|(rx, tx, _pid)| (rx, tx));

                Some((result, gui_ipc))
            })
            .boxed(),
            pending_connect_replies: Vec::new(),
            unconfirmed_credential: None,
        };

        if let Some(response) = migration_response {
            let _ = controller.handle_service_ipc_msg(response).await?;
        }
        if let Some(release) = update_ready {
            controller.handle_update_notification(Some(release))?;
        }

        controller.main_loop().await?;

        Ok(())
    }

    pub async fn main_loop(mut self) -> Result<()> {
        self.notify_if_updated().await?;
        self.maybe_start_session().await?;
        self.update_telemetry_context().await?;
        self.notify_device_trust_changed()?;
        self.refresh_ui_state();

        if !ran_before::get().await? || !self.general_settings.start_minimized {
            let (_, session_view_model) = self.build_ui_state();

            self.integration.show_overview_page(&session_view_model)?;
            self.reload_device_trust().await?;
        }

        loop {
            match self.tick().await {
                EventloopTick::IpcMsg(msg) => {
                    let msg = msg
                        .context("IPC closed")?
                        .context("Failed to read from IPC")?;

                    match self.handle_service_ipc_msg(msg).await? {
                        ControlFlow::Break(()) => break,
                        ControlFlow::Continue(()) => continue,
                    };
                }

                EventloopTick::ControllerRequest(Some(req)) => self.handle_request(req).await?,
                EventloopTick::ControllerRequest(None) => {
                    tracing::warn!("Controller channel closed, breaking main loop");
                    break;
                }
                EventloopTick::NewInstanceLaunched(None) => {
                    return Err(anyhow!("GUI IPC socket closed"));
                }
                EventloopTick::NewInstanceLaunched(Some(Err(e))) => {
                    tracing::debug!("Failed to accept IPC connection from new GUI instance: {e:#}");
                }
                EventloopTick::NewInstanceLaunched(Some(Ok((mut read, mut write)))) => {
                    let client_msg = read.next().await;

                    let reply = match self.handle_gui_ipc_msg(client_msg).await {
                        Ok(GuiIpcReply::Now(reply)) => reply,
                        Ok(GuiIpcReply::WhenConnected) => {
                            self.pending_connect_replies.push(write);

                            continue;
                        }
                        Err(e) => {
                            tracing::debug!("Failed to handle GUI IPC message: {e:#}");

                            Err(gui_ipc_msg::ServerError::Other(format!("{e:#}")))
                        }
                    };

                    if let Err(e) = write.send(&reply).await {
                        tracing::debug!("Failed to reply to GUI IPC message: {e:#}")
                    }
                }
                EventloopTick::QuitTimeoutElapsed => {
                    tracing::warn!(
                        timeout = ?QUIT_TIMEOUT,
                        "Timed out waiting for `DisconnectedGracefully` from tunnel service; quitting anyway"
                    );

                    break;
                }
            }
        }

        tracing::debug!("Closing...");

        if let Err(error) = self.ipc_client.close().await {
            tracing::error!("ipc_client: {error:#}");
        }

        // Don't close telemetry here, `run` will close it.

        Ok(())
    }

    /// Resume a browser-authenticated session at startup when connect-on-start is enabled.
    async fn maybe_start_session(&mut self) -> Result<()> {
        let Some(credential) = self.auth.credential().cloned() else {
            tracing::info!("No token, starting in signed-out state");
            return Ok(());
        };
        self.notify_settings_changed()?;

        // For backwards-compatibility prior to MDM-config, also connect if not configured.
        if self.connect_on_start().is_some_and(|connect| !connect) {
            return Ok(());
        }

        self.start_session(credential).await?;

        Ok(())
    }

    async fn tick(&mut self) -> EventloopTick {
        std::future::poll_fn(|cx| {
            if let Some(quit_timeout) = self.quit_timeout.as_mut()
                && quit_timeout.poll_unpin(cx).is_ready()
            {
                return Poll::Ready(EventloopTick::QuitTimeoutElapsed);
            }

            if let Poll::Ready(maybe_ipc) = self.ipc_rx.poll_next_unpin(cx) {
                return Poll::Ready(EventloopTick::IpcMsg(maybe_ipc));
            }

            if let Poll::Ready(maybe_req) = self.ctrl_rx.poll_next_unpin(cx) {
                return Poll::Ready(EventloopTick::ControllerRequest(maybe_req));
            }

            if let Poll::Ready(new_instance) = self.gui_ipc_clients.poll_next_unpin(cx) {
                return Poll::Ready(EventloopTick::NewInstanceLaunched(new_instance));
            }

            Poll::Pending
        })
        .await
    }

    async fn start_session(&mut self, credential: auth::Credential) -> Result<()> {
        match self.status {
            Status::Disconnected => {}
            Status::Quitting => Err(anyhow!("Can't connect to Firezone, we're quitting"))?,
            Status::TunnelReady { .. } => Err(anyhow!(
                "Can't connect to Firezone, we're already connected."
            ))?,
            Status::WaitingForPortal | Status::WaitingForTunnel => Err(anyhow!(
                "Can't connect to Firezone, we're already connecting."
            ))?,
        }

        tracing::debug!(api_url = %credential.sign_in_settings.api_url, "Starting connlib...");

        self.send_ipc(&service::ClientMsg::Connect {
            token: credential.token,
            is_internet_resource_active: self.general_settings.internet_resource_enabled(),
            api_url: credential.sign_in_settings.api_url,
        })
        .await?;

        self.notify_settings_changed()?;

        // Change the status after we begin connecting
        self.status = Status::WaitingForPortal;

        self.connected_as = None;

        self.refresh_ui_state();

        Ok(())
    }

    async fn update_telemetry_context(&mut self) -> Result<()> {
        if !self.telemetry_allowed {
            return Ok(());
        }

        telemetry::start(self.api_url().as_str(), crate::RELEASE, telemetry::GUI_DSN);

        self.send_ipc(&service::ClientMsg::StartTelemetry {
            release: crate::RELEASE.to_string(),
        })
        .await?;

        Ok(())
    }

    async fn handle_deep_link(&mut self, url: &Url) -> Result<()> {
        if deep_link::is_install_update(url) {
            self.install_update().await?;
            return Ok(());
        }

        let auth_response =
            deep_link::parse_auth_callback(url).context("Couldn't parse scheme request")?;

        tracing::info!("Received deep link over IPC");

        let control_plane = auth_response.control_plane;
        // Uses `std::fs`
        let credential = match self.auth.handle_response(auth_response) {
            Ok(credential) => credential,
            Err(error) => {
                self.notify_settings_changed()?;
                return Err(error).context("Couldn't handle auth response");
            }
        };
        let patch = if let Some((auth_url, api_url)) = control_plane.and_then(ControlPlane::urls) {
            let settings = &mut credential.sign_in_settings;
            settings.auth_url = self
                .mdm_settings
                .auth_url
                .clone()
                .unwrap_or(auth_url.clone());
            settings.api_url = self.mdm_settings.api_url.clone().unwrap_or(api_url.clone());
            AdvancedSettingsPatch {
                auth_url: self.mdm_settings.auth_url.is_none().then_some(auth_url),
                api_url: self.mdm_settings.api_url.is_none().then_some(api_url),
                log_filter: None,
            }
        } else {
            AdvancedSettingsPatch::default()
        };
        let credential = credential.clone();
        self.notify_settings_changed()?;
        if !patch.is_empty() {
            self.send_ipc(&service::ClientMsg::PatchAdvancedSettings(patch))
                .await?;
        }
        self.start_session(credential).await?;
        self.update_telemetry_context().await?;

        Ok(())
    }

    async fn handle_request(&mut self, req: ControllerRequest) -> Result<()> {
        use ControllerRequest::*;

        match req {
            ApplyClientSettings(settings) => {
                let (general_settings, patch) = match settings.apply(
                    &self.mdm_settings,
                    self.general_settings.clone(),
                    self.advanced_settings.clone(),
                ) {
                    Ok(settings) => settings,
                    Err(e) => {
                        self.integration
                            .show_notification("Failed to save settings", format!("{e:#}"))?;
                        return Ok(());
                    }
                };

                self.apply_client_settings(general_settings, patch).await?;
            }
            ResetClientSettings => {
                let defaults = AdvancedSettings::default();

                self.apply_client_settings(
                    GeneralSettings {
                        start_minimized: true,
                        start_on_login: None,
                        connect_on_start: None,
                        account_slug: None,
                        ..self.general_settings.clone()
                    },
                    AdvancedSettingsPatch {
                        auth_url: Some(defaults.auth_url),
                        api_url: Some(defaults.api_url),
                        log_filter: None,
                    },
                )
                .await?;
            }
            ApplyLogFilter(log_filter) => {
                self.send_ipc(&service::ClientMsg::PatchAdvancedSettings(
                    AdvancedSettingsPatch {
                        log_filter: Some(log_filter),
                        ..Default::default()
                    },
                ))
                .await?;
            }
            ClearLogs(completion_tx) => {
                if self.clear_logs_callback.is_some() {
                    tracing::error!(
                        "Can't clear logs, we're already waiting on another log-clearing operation"
                    );
                }
                if let Err(error) = logging::clear_gui_logs().await {
                    tracing::error!("Failed to clear GUI logs: {error:#}");
                }
                self.send_ipc(&service::ClientMsg::ClearLogs).await?;
                self.clear_logs_callback = Some(completion_tx);
            }
            ExportLogs { path, stem } => {
                // Exporting logs is a best-effort diagnostic action, so a failure must
                // notify the user rather than bring down the whole controller.
                if let Err(error) = logging::export_logs_to(path, stem).await {
                    tracing::error!("Failed to export logs: {error:#}");
                    let _ = self
                        .integration
                        .show_notification("Failed to export logs", format!("{error:#}"));
                }
            }
            Fail(Failure::Crash) => {
                tracing::error!("Crashing on purpose");
                // SAFETY: Crashing is unsafe
                unsafe { sadness_generator::raise_segfault() }
            }
            Fail(Failure::Error) => Err(anyhow!("Test error"))?,
            Fail(Failure::Panic) => panic!("Test panic"),
            OpenTrayMenu => self.integration.open_tray_menu()?,
            CloseTrayMenu => self.integration.close_tray_menu()?,
            SignIn | SystemTrayMenu(system_tray::Event::SignIn) => {
                let signed_in_with = Self::configured_sign_in_settings(
                    &self.mdm_settings,
                    &self.general_settings,
                    &self.advanced_settings,
                );

                let url = self
                    .auth
                    .start_sign_in(signed_in_with)
                    .context("Couldn't start sign-in flow")?
                    .to_url();
                self.notify_settings_changed()?;
                self.refresh_ui_state();

                #[cfg(debug_assertions)]
                if auth::portal_auth_skipped() {
                    let callback_url = deep_link::fake_callback_url(&url)
                        .context("Couldn't fabricate deep-link")?;

                    // Simulate sign-in.
                    tokio::time::sleep(Duration::from_millis(500)).await;

                    self.handle_deep_link(&callback_url).await?;
                    return Ok(());
                }

                self.integration
                    .open_url(url.expose_secret())
                    .context("Couldn't open auth page")?;
            }
            SystemTrayMenu(system_tray::Event::InstallUpdate) => self.install_update().await?,
            SystemTrayMenu(system_tray::Event::AddFavorite(resource_id)) => {
                self.general_settings.favorite_resources.insert(resource_id);
                self.refresh_favorite_resources().await?;
            }
            SystemTrayMenu(system_tray::Event::AdminPortal) => self
                .integration
                .open_url(self.auth_url())
                .context("Couldn't open auth page")?,
            SystemTrayMenu(system_tray::Event::Copy(s)) => arboard::Clipboard::new()
                .context("Couldn't access clipboard")?
                .set_text(s)
                .context("Couldn't copy resource URL or other text to clipboard")?,
            SystemTrayMenu(system_tray::Event::CancelSignIn) => match &self.status {
                Status::Disconnected | Status::WaitingForPortal => {
                    tracing::info!("Calling `sign_out` to cancel sign-in");
                    self.sign_out().await?;
                }
                Status::Quitting => tracing::error!("Can't cancel sign-in while already quitting"),
                Status::TunnelReady { .. } => tracing::error!(
                    "Can't cancel sign-in, the tunnel is already up. This is a logic error in the code."
                ),
                Status::WaitingForTunnel => {
                    tracing::debug!(
                        "Connlib is already raising the tunnel, calling `sign_out` anyway"
                    );
                    self.sign_out().await?;
                }
            },
            SystemTrayMenu(system_tray::Event::RemoveFavorite(resource_id)) => {
                self.general_settings
                    .favorite_resources
                    .remove(&resource_id);
                self.refresh_favorite_resources().await?;
            }
            SystemTrayMenu(system_tray::Event::EnableInternetResource) => {
                self.set_internet_resource_enabled(true).await?;
            }
            SystemTrayMenu(system_tray::Event::DisableInternetResource) => {
                self.set_internet_resource_enabled(false).await?;
            }
            SystemTrayMenu(system_tray::Event::ShowWindow(window)) => {
                match window {
                    system_tray::Window::About => self.integration.show_about_page()?,
                    system_tray::Window::Settings => self.integration.show_settings_page(
                        self.mdm_settings.clone(),
                        self.general_settings.clone(),
                        self.advanced_settings.clone(),
                        self.signed_in_with().cloned(),
                    )?,
                };
                self.reload_device_trust().await?;

                // When the About or Settings windows are hidden / shown, log the
                // run ID and uptime. This makes it easy to check client stability on
                // dev or test systems without parsing the whole log file.
                let uptime_info = self.uptime.info();
                tracing::debug!(
                    uptime_s = uptime_info.uptime.as_secs(),
                    run_id = uptime_info.run_id.to_string(),
                    "Uptime info"
                );
            }
            SignOut | SystemTrayMenu(system_tray::Event::SignOut) => {
                tracing::info!("User asked to sign out");
                self.sign_out().await?;
            }
            SystemTrayMenu(system_tray::Event::Url(url)) => self
                .integration
                .open_url(&url)
                .context("Couldn't open URL from system tray")?,
            SystemTrayMenu(system_tray::Event::Quit) => {
                tracing::info!("User clicked Quit in the menu");
                self.status = Status::Quitting;
                self.quit_timeout = Some(Box::pin(tokio::time::sleep(QUIT_TIMEOUT)));
                // Once the Tunnel service answers, we disconnect and quit.
                if self.release.is_some() {
                    self.install_update().await?;
                } else {
                    self.send_ipc(&service::ClientMsg::Disconnect).await?;
                }
                self.refresh_ui_state();
            }
            UpdateState => {
                self.notify_settings_changed()?;
                self.notify_device_trust_changed()?;

                let file_count = logging::count_logs()
                    .await
                    .context("Failed to count log files")?;
                self.integration.notify_logs_recounted(&file_count)?;

                self.refresh_ui_state();
            }
            ResetConnlib => self.send_ipc(&service::ClientMsg::ManualReset).await?,
            SetDeveloperSettingsUnlocked(unlocked) => {
                self.developer_settings.unlocked = unlocked;

                self.integration
                    .save_developer_settings(self.developer_settings)
                    .await?;

                if !unlocked && self.developer_settings.force_relayed_connections {
                    self.developer_settings.force_relayed_connections = false;
                    self.send_ipc(&service::ClientMsg::SetForceRelayedConnections(false))
                        .await?;
                }

                self.notify_settings_changed()?;
            }
            SetForceRelayedConnections(enabled) => {
                self.developer_settings.force_relayed_connections = enabled;
                self.send_ipc(&service::ClientMsg::SetForceRelayedConnections(enabled))
                    .await?;

                self.notify_settings_changed()?;
            }
        }
        Ok(())
    }

    /// Saves the general settings and forwards advanced settings changes to the Tunnel service.
    async fn apply_client_settings(
        &mut self,
        general_settings: GeneralSettings,
        patch: AdvancedSettingsPatch,
    ) -> Result<()> {
        self.general_settings = general_settings;

        self.integration
            .save_general_settings(&self.general_settings)
            .await?;

        gui::set_autostart(self.start_on_login()).await?;

        self.notify_settings_changed()?;

        if !patch.is_empty() {
            self.send_ipc(&service::ClientMsg::PatchAdvancedSettings(patch))
                .await?;
        }

        Ok(())
    }

    async fn handle_service_ipc_msg(&mut self, msg: service::ServerMsg) -> Result<ControlFlow<()>> {
        match msg {
            service::ServerMsg::ClearedLogs(result) => {
                let Some(tx) = self.clear_logs_callback.take() else {
                    return Err(anyhow!(
                        "Can't handle `IpcClearedLogs` when there's no callback waiting for a `ClearLogs` result"
                    ));
                };
                tx.send(result)
                    .map_err(|_| anyhow!("Couldn't send `ClearLogs` result to Tauri task"))?;

                let file_count = logging::count_logs()
                    .await
                    .context("Failed to count log files")?;
                self.integration.notify_logs_recounted(&file_count)?;
            }
            service::ServerMsg::ConnectResult(result) => {
                self.handle_connect_result(result).await?;
            }
            service::ServerMsg::DisconnectedGracefully => {
                if let Status::Quitting = self.status {
                    return Ok(ControlFlow::Break(()));
                }
            }
            service::ServerMsg::OnDisconnect {
                user_msg,
                log_msg,
                requires_sign_in,
                is_user_facing,
            } => {
                // A user-facing message is product copy, not a diagnostic, so it stays out of
                // telemetry: `ERROR` and `WARN` both become telemetry events.
                if is_user_facing {
                    tracing::info!("Connlib disconnected: {log_msg}");
                } else {
                    tracing::error!("Connlib disconnected: {log_msg}");
                }

                if requires_sign_in {
                    self.sign_out().await?;
                } else {
                    self.disconnect().await?;
                }

                let title = if requires_sign_in {
                    "Your Firezone session has ended"
                } else {
                    "Firezone disconnected"
                };
                self.integration.show_notification(title, user_msg)?;
            }
            service::ServerMsg::ConnectedToPortal(connected) => {
                if connected.actor_name.is_empty() {
                    tracing::warn!("Portal did not name the actor on `init`");
                }

                telemetry::set_account_slug(connected.account_slug.clone());

                self.connected_as = Some(connected);
                self.refresh_ui_state();
            }
            service::ServerMsg::OnUpdateResources(resources) => {
                if !self.status.needs_resource_updates() {
                    return Ok(ControlFlow::Continue(()));
                }

                // If this is the first time we receive resources, show the notification that we are connected.
                if let &Status::WaitingForTunnel = &self.status {
                    self.integration.show_notification(
                        "Firezone connected",
                        "You are now signed in and able to access resources.",
                    )?;
                }

                tracing::debug!(len = resources.len(), "Got new Resources");

                self.status = Status::TunnelReady { resources };
                self.resolve_connect_replies(Ok(gui_ipc_msg::ServerMsg::Ack))
                    .await;

                self.refresh_ui_state();
                self.update_disabled_resources().await?;
            }
            service::ServerMsg::InstallUpdateStaged => {
                if let Status::Quitting = self.status {
                    tracing::info!("Update is staged and installs once we quit");
                    self.send_ipc(&service::ClientMsg::Disconnect).await?;

                    return Ok(ControlFlow::Continue(()));
                }

                tracing::info!("Update is staged, quitting so that it installs");

                if let Some(release) = &self.release
                    && let Err(e) = self
                        .integration
                        .show_update_progress(Some(&release.version))
                {
                    tracing::warn!("Failed to show update progress: {e:#}");
                }

                return Ok(ControlFlow::Break(()));
            }
            service::ServerMsg::TerminatingGracefully => {
                tracing::info!("Tunnel service exited gracefully");

                if self.integration.is_installer_running() {
                    let version = self.release.as_ref().map(|release| &release.version);
                    if let Err(e) = self.integration.show_update_progress(version) {
                        tracing::warn!("Failed to show update progress: {e:#}");
                    }

                    return Ok(ControlFlow::Break(()));
                }

                self.integration
                    .set_tray_icon(system_tray::icon_terminating());
                self.integration.show_notification(
                    "Firezone disconnected",
                    "The Firezone Tunnel service was shut down, quitting GUI process.",
                )?;

                return Ok(ControlFlow::Break(()));
            }
            service::ServerMsg::Hello { .. } => {}
            service::ServerMsg::AdvancedSettingsApplied(Ok(new)) => {
                self.advanced_settings = new;
                if let Err(e) = self
                    .log_filter_reloader
                    .reload(&self.advanced_settings.log_filter)
                {
                    tracing::warn!("Failed to reload GUI log filter: {e:#}");
                }

                if let Err(e) = try_delete_legacy_config(&self.legacy_advanced_settings_path) {
                    tracing::warn!("{e:#}")
                }

                self.notify_settings_changed()?;
                self.refresh_ui_state();
            }
            service::ServerMsg::AdvancedSettingsApplied(Err(err)) => {
                tracing::error!("Tunnel service failed to save advanced settings: {err}");
                self.integration
                    .show_notification("Failed to save settings", &err)?;
            }
            service::ServerMsg::UpdateReady(release) => self.handle_update_notification(release)?,
            service::ServerMsg::InstallUpdateFailed(error) => {
                if let Status::Quitting = self.status {
                    tracing::debug!("Failed to install update: {error}");
                    self.send_ipc(&service::ClientMsg::Disconnect).await?;

                    return Ok(ControlFlow::Continue(()));
                }

                self.integration
                    .show_notification("Failed to install update", error)?;
            }
            service::ServerMsg::X509Certificate(result) => {
                self.x509 = result;

                self.notify_device_trust_changed()?;
                self.refresh_ui_state();
            }
            service::ServerMsg::GatewayVersionMismatch { resource_id } => {
                let (resource, site) = self.resource_by_id(resource_id)?;

                self.integration.show_notification(
                    format!("Failed to connect to '{}'", resource.name()),
                    format!("Your Firezone Client is incompatible with all Gateways in the site '{}'. Please update your Client to the latest version and contact your administrator if the issue persists.", site.name)
                )?;
            }
            service::ServerMsg::AllGatewaysOffline { resource_id } => {
                let (resource, site) = self.resource_by_id(resource_id)?;

                self.integration.show_notification(
                    format!("Failed to connect to '{}'", resource.name()),
                    format!("All Gateways in the site '{}' are offline. Contact your administrator to resolve this issue.", site.name),
                )?;
            }
        }
        Ok(ControlFlow::Continue(()))
    }

    async fn handle_gui_ipc_msg(
        &mut self,
        maybe_msg: Option<Result<gui_ipc_msg::ClientMsg>>,
    ) -> Result<GuiIpcReply> {
        let client_msg = maybe_msg
            .context("No message received")?
            .context("Failed to read message")?;

        let reply = match client_msg {
            gui_ipc_msg::ClientMsg::Deeplink(url) => {
                match self.handle_deep_link(&url).await {
                    Ok(()) => {}
                    Err(error)
                        if error
                            .any_downcast_ref::<auth::Error>()
                            .is_some_and(|e| matches!(e, auth::Error::NoInflightRequest)) =>
                    {
                        tracing::debug!("Ignoring deep-link; no local state");
                    }
                    Err(error) => {
                        tracing::error!("`handle_deep_link` failed: {error:#}");
                    }
                }

                gui_ipc_msg::ServerMsg::Ack
            }
            gui_ipc_msg::ClientMsg::NewInstance => {
                let (_, session_view_model) = self.build_ui_state();

                self.integration.show_overview_page(&session_view_model)?;
                self.reload_device_trust().await?;

                gui_ipc_msg::ServerMsg::Ack
            }
            gui_ipc_msg::ClientMsg::OpenTrayMenu => {
                self.handle_request(ControllerRequest::OpenTrayMenu).await?;

                gui_ipc_msg::ServerMsg::Ack
            }
            gui_ipc_msg::ClientMsg::CloseTrayMenu => {
                self.handle_request(ControllerRequest::CloseTrayMenu)
                    .await?;

                gui_ipc_msg::ServerMsg::Ack
            }
            gui_ipc_msg::ClientMsg::ListResources => {
                let Status::TunnelReady { resources } = &self.status else {
                    return Ok(GuiIpcReply::Now(Err(
                        gui_ipc_msg::ServerError::NotConnected,
                    )));
                };

                gui_ipc_msg::ServerMsg::Resources(resources.clone())
            }
            gui_ipc_msg::ClientMsg::SetInternetResourceEnabled(enabled) => {
                self.set_internet_resource_enabled(enabled).await?;

                gui_ipc_msg::ServerMsg::Ack
            }
            gui_ipc_msg::ClientMsg::Status => gui_ipc_msg::ServerMsg::Status(match &self.status {
                Status::TunnelReady { .. } => gui_ipc_msg::TunnelStatus::Connected {
                    account_slug: self
                        .connected_as
                        .as_ref()
                        .map(|connected| connected.account_slug.clone()),
                    actor_name: self
                        .connected_as
                        .as_ref()
                        .map(|connected| connected.actor_name.clone()),
                },
                Status::WaitingForPortal | Status::WaitingForTunnel => {
                    gui_ipc_msg::TunnelStatus::Connecting
                }
                Status::Disconnected | Status::Quitting => gui_ipc_msg::TunnelStatus::Disconnected,
            }),
            gui_ipc_msg::ClientMsg::SignOut => {
                self.sign_out().await?;

                gui_ipc_msg::ServerMsg::Ack
            }
            gui_ipc_msg::ClientMsg::Connect { token } => {
                return self.connect_over_gui_ipc(token).await;
            }
            gui_ipc_msg::ClientMsg::Disconnect => {
                self.disconnect().await?;

                gui_ipc_msg::ServerMsg::Ack
            }
            gui_ipc_msg::ClientMsg::ListAdditionalHostCandidates => {
                gui_ipc_msg::ServerMsg::AdditionalHostCandidates(
                    self.advanced_settings.additional_host_candidates.clone(),
                )
            }
            gui_ipc_msg::ClientMsg::SetAdditionalHostCandidates(ips) => {
                self.send_ipc(&service::ClientMsg::SetAdditionalHostCandidates(
                    ips.clone(),
                ))
                .await?;
                // The Tunnel service only replies if saving them fails.
                self.advanced_settings.additional_host_candidates = ips;

                gui_ipc_msg::ServerMsg::Ack
            }
        };

        Ok(GuiIpcReply::Now(Ok(reply)))
    }

    /// Starts a session for the CLI, with `token` or else with the stored one.
    ///
    /// A running or starting session is left alone, even if a token was supplied:
    /// a script re-running `connect` must not tear down the tunnel.
    async fn connect_over_gui_ipc(&mut self, token: Option<SecretString>) -> Result<GuiIpcReply> {
        match self.status {
            Status::TunnelReady { .. } => {
                return Ok(GuiIpcReply::Now(Ok(gui_ipc_msg::ServerMsg::Ack)));
            }
            Status::WaitingForPortal => return Ok(GuiIpcReply::WhenConnected),
            Status::WaitingForTunnel => return Ok(GuiIpcReply::WhenConnected),
            Status::Disconnected => {}
            Status::Quitting => {}
        }

        let credential = match token {
            Some(token) => {
                let credential = auth::Credential {
                    token,
                    sign_in_settings: self.effective_sign_in_settings(),
                };
                self.unconfirmed_credential = Some(credential.clone());

                credential
            }
            None => {
                let Some(credential) = self.auth.credential().cloned() else {
                    return Ok(GuiIpcReply::Now(Err(
                        gui_ipc_msg::ServerError::NotSignedIn {
                            sign_in_url: self.headless_sign_in_url(),
                        },
                    )));
                };

                credential
            }
        };

        self.start_session(credential).await?;

        Ok(GuiIpcReply::WhenConnected)
    }

    async fn handle_connect_result(&mut self, result: Result<(), String>) -> Result<()> {
        let Status::WaitingForPortal = &self.status else {
            tracing::debug!(current_state = ?self.status, "Ignoring `ConnectResult`");

            return Ok(());
        };

        match result {
            Ok(()) => {
                match self.unconfirmed_credential.take() {
                    Some(credential) => self
                        .auth
                        .sign_in_with_token(&credential.token, credential.sign_in_settings),
                    None => self.auth.accept_browser_sign_in(),
                }
                ran_before::set().await?;
                self.status = Status::WaitingForTunnel;
                self.refresh_ui_state();
                Ok(())
            }
            Err(error) => {
                // We log this here directly instead of forwarding it because errors hard-abort the event-loop and we still want to be able to export logs and stuff.
                // See <https://github.com/firezone/firezone/issues/6547>.
                tracing::error!("Failed to connect to Firezone: {error}");

                // `disconnect` answers whatever is still pending with `NotConnected`;
                // the portal's reason is the more useful one, so it goes out first.
                self.resolve_connect_replies(Err(gui_ipc_msg::ServerError::Other(error)))
                    .await;
                match self.unconfirmed_credential.take() {
                    Some(_) => self.disconnect().await?,
                    None => self.sign_out().await?,
                }

                Ok(())
            }
        }
    }

    /// Sends `reply` to every CLI waiting on `Connect`.
    ///
    /// A CLI that gave up waiting has closed its end, which is not our failure.
    async fn resolve_connect_replies(
        &mut self,
        reply: Result<gui_ipc_msg::ServerMsg, gui_ipc_msg::ServerError>,
    ) {
        for mut write in self.pending_connect_replies.drain(..) {
            if let Err(e) = write.send(&reply).await {
                tracing::debug!("Failed to reply to GUI IPC `Connect`: {e:#}");
            }
        }
    }

    /// Set (or clear) update notification
    fn handle_update_notification(&mut self, release: Option<updates::Release>) -> Result<()> {
        let Some(release) = release else {
            self.release = None;
            self.refresh_ui_state();
            return Ok(());
        };

        self.release = Some(release.clone());
        self.refresh_ui_state();

        self.integration.show_update_notification(release)?;

        Ok(())
    }

    async fn notify_if_updated(&mut self) -> Result<()> {
        let ours = updates::current_version()?;
        let last = self.general_settings.last_version.replace(ours.clone());

        if last.as_ref() == Some(&ours) {
            return Ok(());
        }
        if last.is_some_and(|last| last < ours) {
            self.integration.show_notification(
                "Firezone updated",
                format!("Firezone was updated to {ours}."),
            )?;
        }

        if let Err(e) = self
            .integration
            .save_general_settings(&self.general_settings)
            .await
        {
            tracing::warn!("Failed to save the version that ran last: {e:#}");
        }

        Ok(())
    }

    async fn install_update(&mut self) -> Result<()> {
        let Some(release) = &self.release else {
            tracing::debug!("No update to install");
            return Ok(());
        };

        tracing::info!(version = %release.version, "Installing update");

        self.send_ipc(&service::ClientMsg::InstallUpdate).await?;

        Ok(())
    }

    async fn set_internet_resource_enabled(&mut self, enabled: bool) -> Result<()> {
        self.general_settings.internet_resource_enabled = Some(enabled);
        self.update_disabled_resources().await?;

        Ok(())
    }

    async fn update_disabled_resources(&mut self) -> Result<()> {
        self.integration
            .save_general_settings(&self.general_settings)
            .await?;

        let state = self.general_settings.internet_resource_enabled();

        self.send_ipc(&service::ClientMsg::SetInternetResourceState(state))
            .await?;
        self.refresh_ui_state();

        Ok(())
    }

    /// Saves the current settings (including favorites) to disk and refreshes the tray menu
    async fn refresh_favorite_resources(&mut self) -> Result<()> {
        self.integration
            .save_general_settings(&self.general_settings)
            .await?;
        self.refresh_ui_state();
        Ok(())
    }

    fn build_ui_state(&self) -> (system_tray::ConnlibState, SessionViewModel) {
        // A browser round-trip is in flight, which is the one state connlib knows nothing about.
        if self.auth.ongoing_request().is_some() {
            return (
                system_tray::ConnlibState::WaitingForBrowser,
                SessionViewModel::Loading,
            );
        }

        match &self.status {
            Status::Disconnected => (
                system_tray::ConnlibState::SignedOut,
                SessionViewModel::SignedOut,
            ),
            Status::Quitting => (
                system_tray::ConnlibState::Quitting,
                SessionViewModel::Loading,
            ),
            Status::TunnelReady { resources } => match &self.connected_as {
                Some(connected) => (
                    system_tray::ConnlibState::SignedIn(system_tray::SignedIn {
                        actor_name: connected.actor_name.clone(),
                        favorite_resources: self.general_settings.favorite_resources.clone(),
                        internet_resource_enabled: self.general_settings.internet_resource_enabled,
                        resources: resources.clone(),
                    }),
                    SessionViewModel::SignedIn {
                        account_slug: connected.account_slug.clone(),
                        actor_name: connected.actor_name.clone(),
                    },
                ),
                None => (
                    system_tray::ConnlibState::WaitingForPortal,
                    SessionViewModel::Loading,
                ),
            },
            Status::WaitingForPortal => (
                system_tray::ConnlibState::WaitingForPortal,
                SessionViewModel::Loading,
            ),
            Status::WaitingForTunnel => (
                system_tray::ConnlibState::WaitingForTunnel,
                SessionViewModel::Loading,
            ),
        }
    }

    /// Refreshes our UI state (i.e. tray-menu and GUI).
    fn refresh_ui_state(&mut self) {
        let (connlib, session_view_model) = self.build_ui_state();

        self.integration.set_tray_menu(system_tray::AppState {
            connlib,
            release: self.release.clone(),
            hide_admin_portal_menu_item: self
                .mdm_settings
                .hide_admin_portal_menu_item
                .is_some_and(|hide| hide),
            support_url: self.mdm_settings.support_url.clone(),
        });
        if let Err(e) = self.integration.notify_session_changed(&session_view_model) {
            tracing::warn!("Failed to send notify session change: {e:#}")
        }
    }

    /// Ends the session without discarding an accepted credential.
    async fn disconnect(&mut self) -> Result<()> {
        match self.status {
            Status::Quitting => return Ok(()),
            Status::Disconnected
            | Status::TunnelReady { .. }
            | Status::WaitingForPortal
            | Status::WaitingForTunnel => {}
        }
        if self.auth.credential().is_none()
            && self.auth.ongoing_request().is_none()
            && !self.auth.is_signed_out()
        {
            self.auth.sign_out()?;
        }
        self.status = Status::Disconnected;
        self.connected_as = None;
        self.unconfirmed_credential = None;
        self.notify_settings_changed()?;
        self.resolve_connect_replies(Err(gui_ipc_msg::ServerError::NotConnected))
            .await;
        telemetry::set_account_slug(None);
        tracing::debug!("disconnecting connlib");
        // This is redundant if the token is expired, in that case
        // connlib already disconnected itself.
        self.send_ipc(&service::ClientMsg::Disconnect).await?;
        self.refresh_ui_state();
        Ok(())
    }

    /// Ends the session and discards the token, so the next one starts at sign-in.
    async fn sign_out(&mut self) -> Result<()> {
        match self.status {
            Status::Quitting => return Ok(()),
            Status::Disconnected
            | Status::TunnelReady { .. }
            | Status::WaitingForPortal
            | Status::WaitingForTunnel => {}
        }
        self.auth.sign_out()?;

        self.disconnect().await
    }

    fn resource_by_id(&self, resource_id: ResourceId) -> Result<(ResourceView, Site)> {
        let Status::TunnelReady { resources } = &self.status else {
            anyhow::bail!(
                "No resource list available, cannot show notification about unreachable resource"
            )
        };

        let resource = resources
            .iter()
            .find(|r| r.id() == resource_id)
            .context("Unknown resource")?;

        let site = resource.sites().first().context("No site")?;

        Ok((resource.clone(), site.clone()))
    }

    async fn send_ipc(&mut self, msg: &service::ClientMsg) -> Result<()> {
        self.ipc_client
            .send(msg)
            .await
            .context("Failed to send IPC message")
    }

    fn effective_sign_in_settings(&self) -> SignInSettings {
        self.signed_in_with().cloned().unwrap_or_else(|| {
            Self::configured_sign_in_settings(
                &self.mdm_settings,
                &self.general_settings,
                &self.advanced_settings,
            )
        })
    }

    fn configured_sign_in_settings(
        mdm: &MdmSettings,
        general: &GeneralSettings,
        advanced: &AdvancedSettings,
    ) -> SignInSettings {
        SignInSettings {
            account_slug: mdm
                .account_slug
                .clone()
                .or_else(|| general.account_slug.clone()),
            auth_url: mdm.auth_url.as_ref().unwrap_or(&advanced.auth_url).clone(),
            api_url: mdm.api_url.as_ref().unwrap_or(&advanced.api_url).clone(),
        }
    }

    fn signed_in_with(&self) -> Option<&SignInSettings> {
        self.unconfirmed_credential
            .as_ref()
            .map(|credential| &credential.sign_in_settings)
            .or_else(|| self.auth.captured_sign_in_settings())
    }

    fn notify_settings_changed(&mut self) -> Result<()> {
        self.integration.notify_settings_changed(
            self.mdm_settings.clone(),
            self.general_settings.clone(),
            self.advanced_settings.clone(),
            self.signed_in_with().cloned(),
        )?;
        self.integration
            .notify_developer_settings_changed(DeveloperSettingsViewModel {
                unlocked: self.developer_settings.unlocked,
                force_relayed_connections: self.developer_settings.force_relayed_connections,
            })?;

        Ok(())
    }

    /// Asks the Tunnel service to re-read the platform keystore.
    ///
    /// Sent for every shown window: the tray menu re-shows the same windows for the life of
    /// the process, so only this keeps the Device Trust page's certificate current. Fire-and-forget:
    /// the fresh read arrives as an ordinary [`service::ServerMsg::X509Certificate`] push.
    async fn reload_device_trust(&mut self) -> Result<()> {
        self.send_ipc(&service::ClientMsg::ReloadX509).await
    }

    /// Tells the GUI what the Tunnel service last loaded from the keystore.
    fn notify_device_trust_changed(&self) -> Result<()> {
        let certificate = self.x509.as_ref().ok().and_then(Option::as_ref);
        self.integration.notify_device_trust_changed(certificate)?;

        Ok(())
    }

    fn auth_url(&self) -> &Url {
        self.signed_in_with()
            .map(|settings| &settings.auth_url)
            .unwrap_or_else(|| {
                self.mdm_settings
                    .auth_url
                    .as_ref()
                    .unwrap_or(&self.advanced_settings.auth_url)
            })
    }

    fn api_url(&self) -> &Url {
        self.signed_in_with()
            .map(|settings| &settings.api_url)
            .unwrap_or_else(|| {
                self.mdm_settings
                    .api_url
                    .as_ref()
                    .unwrap_or(&self.advanced_settings.api_url)
            })
    }

    fn account_slug(&self) -> Option<&str> {
        match self.signed_in_with() {
            Some(settings) => settings.account_slug.as_deref(),
            None => self
                .mdm_settings
                .account_slug
                .as_deref()
                .or(self.general_settings.account_slug.as_deref()),
        }
    }

    /// Where the CLI user signs in to be shown a token to copy.
    ///
    /// `as=headless-client` makes the portal display the token instead of
    /// handing it back through a deep link, which only the GUI can receive.
    fn headless_sign_in_url(&self) -> String {
        let mut url = self.auth_url().clone();

        if let Some(account_slug) = self.account_slug() {
            url.set_path(account_slug);
        }

        url.query_pairs_mut().append_pair("as", "headless-client");

        url.to_string()
    }

    fn start_on_login(&self) -> bool {
        self.mdm_settings
            .start_on_login
            .or(self.general_settings.start_on_login)
            .is_some_and(|v| v)
    }

    fn connect_on_start(&self) -> Option<bool> {
        self.mdm_settings
            .connect_on_start
            .or(self.general_settings.connect_on_start)
    }
}

/// Connects to the Tunnel service.
///
/// When the GUI is launched with `--mock-tunnel`, this hands back an in-memory
/// channel served by an in-process mock instead of connecting to the real
/// (root-only) Tunnel service. Debug builds only.
async fn connect_to_tunnel_service(
    socket: SocketId,
) -> Result<(
    ipc::ClientRead<service::ServerMsg>,
    ipc::ClientWrite<service::ClientMsg>,
)> {
    #[cfg(debug_assertions)]
    if socket == SocketId::Tunnel && crate::mock_tunnel::enabled() {
        return Ok(ipc::framed(crate::mock_tunnel::spawn()));
    }

    ipc::connect(socket, ipc::ConnectOptions::default()).await
}

async fn receive_hello(
    ipc_rx: &mut ipc::ClientRead<service::ServerMsg>,
) -> Result<(
    String,
    AdvancedSettings,
    MdmSettings,
    Result<Option<x509_keystore::ParsedCertificate>, x509_keystore::Error>,
    Option<updates::Release>,
)> {
    const TIMEOUT: Duration = Duration::from_secs(5);

    let server_msg = tokio::time::timeout(TIMEOUT, ipc_rx.next())
        .await
        .with_context(|| {
            format!("Timeout while waiting for message from tunnel service for {TIMEOUT:?}")
        })?
        .context("No message received from tunnel service")?
        .context("Failed to receive message from tunnel service")?;

    let service::ServerMsg::Hello {
        firezone_id,
        advanced_settings,
        mdm_settings,
        x509_certificate,
        update_ready,
    } = server_msg
    else {
        bail!("Expected `Hello` from tunnel service but got `{server_msg}`")
    };

    Ok((
        firezone_id,
        advanced_settings,
        mdm_settings,
        x509_certificate,
        update_ready,
    ))
}

fn try_delete_legacy_config(path: &Path) -> Result<()> {
    if !path.exists() {
        return Ok(());
    }

    std::fs::remove_file(path).context("Failed to delete legacy advanced settings")?;

    Ok(())
}

async fn try_migrate_advanced_settings(
    path: &Path,
    ipc_client: &mut ipc::ClientWrite<service::ClientMsg>,
) -> Result<bool> {
    if !path.exists() {
        return Ok(false);
    }

    let content =
        std::fs::read_to_string(path).context("Failed to read legacy advanced settings")?;
    let legacy = serde_json::from_str::<AdvancedSettings>(&content)
        .context("Failed to parse legacy advanced settings")?;
    ipc_client
        .send(&service::ClientMsg::ApplyAdvancedSettings(legacy))
        .await
        .context("Failed to send legacy advanced_settings migration")?;

    Ok(true)
}

#[cfg(test)]
mod tests {
    use std::{net::IpAddr, sync::Arc, time::Instant};

    use connlib_model::{ResourceId, Site, SiteId};
    use parking_lot::{Mutex, MutexGuard};

    use super::*;

    #[tokio::test]
    async fn fails_without_receiving_hello() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();

        // Accept the IPC connection
        let _mock_tunnel = test_controller.tunnel_service_ipc_accept().await;

        let start_error = tokio::time::timeout(Duration::from_secs(6), test_controller.join_handle)
            .await
            .expect("should not timeout")
            .unwrap()
            .unwrap_err();

        assert!(
            start_error
                .any_downcast_ref::<FailedToReceiveHello>()
                .is_some()
        );
    }

    #[tokio::test]
    async fn launches_overview_page_on_startup() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();

        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        tokio::time::sleep(Duration::from_millis(500)).await;

        assert_eq!(test_controller.integration().shown_overview_page.len(), 1);
    }

    #[tokio::test]
    async fn unlocking_the_developer_settings_notifies_the_gui() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        test_controller
            .ctrl_tx
            .send(ControllerRequest::SetDeveloperSettingsUnlocked(true))
            .await
            .unwrap();

        test_controller
            .wait_integration(|i| i.developer_settings.last()?.unlocked.then_some(()))
            .await;
    }

    #[tokio::test]
    async fn hiding_the_developer_settings_stops_forcing_relayed_connections() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;
        test_controller
            .ctrl_tx
            .send(ControllerRequest::SetForceRelayedConnections(true))
            .await
            .unwrap();
        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::SetForceRelayedConnections(true)),
            "expected `SetForceRelayedConnections(true)` but got {msg:?}"
        );

        test_controller
            .ctrl_tx
            .send(ControllerRequest::SetDeveloperSettingsUnlocked(false))
            .await
            .unwrap();

        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::SetForceRelayedConnections(false)),
            "expected `SetForceRelayedConnections(false)` but got {msg:?}"
        );
        test_controller
            .wait_integration(|i| {
                let settings = i.developer_settings.last()?;

                (!settings.force_relayed_connections).then_some(())
            })
            .await;
    }

    #[tokio::test]
    async fn asks_for_a_fresh_certificate_on_every_show() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        // Startup shows the overview page.
        mock_tunnel.rx_reload_x509().await;

        for window in [system_tray::Window::Settings, system_tray::Window::About] {
            test_controller
                .ctrl_tx
                .send(ControllerRequest::SystemTrayMenu(
                    system_tray::Event::ShowWindow(window),
                ))
                .await
                .unwrap();

            mock_tunnel.rx_reload_x509().await;
        }
    }

    #[tokio::test]
    async fn forwards_the_pushed_x509_certificate_to_the_gui() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        let expected = Some(parsed_certificate());
        mock_tunnel
            .tx
            .send(&service::ServerMsg::X509Certificate(Ok(expected.clone())))
            .await
            .unwrap();

        // The greeting's certificate is the first; the pushed one has to land after it.
        let x509 = test_controller
            .wait_integration(|i| i.x509.get(1).cloned())
            .await;

        assert_eq!(x509, expected);
    }

    #[tokio::test]
    async fn a_keystore_read_failure_in_the_greeting_is_hidden_from_the_gui() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel
            .send_hello_with_x509(Err(x509_keystore::Error::UnreadableKeystore {
                message: "Failed to enumerate PKCS#11 tokens".to_owned(),
            }))
            .await;

        let x509 = test_controller
            .wait_integration(|i| i.x509.first().cloned())
            .await;

        assert_eq!(x509, None);
    }

    #[tokio::test]
    async fn a_loaded_certificate_still_signs_in_through_the_browser() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel
            .send_hello_with_x509(Ok(Some(parsed_certificate())))
            .await;
        test_controller
            .wait_integration(|i| i.x509.first().cloned())
            .await
            .expect("the greeting's certificate should reach the GUI");

        test_controller
            .ctrl_tx
            .send(ControllerRequest::SignIn)
            .await
            .unwrap();

        let url = test_controller
            .wait_integration(|i| i.opened_urls.first().cloned())
            .await;
        assert!(url.contains("as=gui-client"), "{url}");

        let connect =
            tokio::time::timeout(Duration::from_millis(200), mock_tunnel.rx_connect()).await;
        assert!(
            connect.is_err(),
            "should wait for the browser rather than connect"
        );
    }

    #[tokio::test]
    async fn a_certificate_does_not_connect_on_start_without_a_token() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test_with_settings(GeneralSettings {
            connect_on_start: Some(true),
            ..Default::default()
        });
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel
            .send_hello_with_x509(Ok(Some(parsed_certificate())))
            .await;

        let connect =
            tokio::time::timeout(Duration::from_millis(500), mock_tunnel.rx_connect()).await;
        assert!(connect.is_err(), "a session requires a stored token");
        assert_eq!(
            test_controller.integration().shown_overview_page,
            [SessionViewModel::SignedOut]
        );
    }

    #[tokio::test]
    async fn shows_page_when_2nd_instance_launches() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();

        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        let (mut gui_rx, mut gui_tx) = test_controller.gui_ipc_connect().await;
        gui_tx
            .send(&gui_ipc_msg::ClientMsg::NewInstance)
            .await
            .unwrap();
        let response = gui_rx.next().await.unwrap().unwrap();

        assert_eq!(test_controller.integration().shown_overview_page.len(), 2);
        assert_eq!(response, Ok(gui_ipc_msg::ServerMsg::Ack))
    }

    #[tokio::test]
    async fn opens_and_closes_the_tray_menu_on_request() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();

        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        let (mut gui_rx, mut gui_tx) = test_controller.gui_ipc_connect().await;
        gui_tx
            .send(&gui_ipc_msg::ClientMsg::OpenTrayMenu)
            .await
            .unwrap();
        let response = gui_rx.next().await.unwrap().unwrap();
        assert_eq!(response, Ok(gui_ipc_msg::ServerMsg::Ack));

        let (mut gui_rx, mut gui_tx) = test_controller.gui_ipc_connect().await;
        gui_tx
            .send(&gui_ipc_msg::ClientMsg::CloseTrayMenu)
            .await
            .unwrap();
        let response = gui_rx.next().await.unwrap().unwrap();
        assert_eq!(response, Ok(gui_ipc_msg::ServerMsg::Ack));

        assert_eq!(test_controller.integration().tray_menu_opens.len(), 1);
        assert_eq!(test_controller.integration().tray_menu_closes.len(), 1);
    }

    #[tokio::test]
    async fn lists_resources_over_gui_ipc() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        let response = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::ListResources)
            .await;
        assert_eq!(response, Err(gui_ipc_msg::ServerError::NotConnected));

        test_controller.sign_in().await;
        mock_tunnel.start_ok().await;
        mock_tunnel.send_resources(vec![dns_resource_foo()]).await;
        test_controller
            .wait_integration(|i| i.nth_notification(0))
            .await;

        let response = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::ListResources)
            .await;
        assert_eq!(
            response,
            Ok(gui_ipc_msg::ServerMsg::Resources(vec![dns_resource_foo()]))
        );
    }

    #[tokio::test]
    async fn enables_internet_resource_over_gui_ipc() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        let response = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::SetInternetResourceEnabled(true))
            .await;

        assert_eq!(response, Ok(gui_ipc_msg::ServerMsg::Ack));
        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::SetInternetResourceState(true)),
            "expected `SetInternetResourceState(true)` but got {msg:?}"
        );
    }

    #[tokio::test]
    async fn connect_over_gui_ipc_needs_a_token() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        let response = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::Connect { token: None })
            .await;

        assert_eq!(
            response,
            Err(gui_ipc_msg::ServerError::NotSignedIn {
                sign_in_url: format!(
                    "{}?as=headless-client",
                    AdvancedSettings::default().auth_url
                ),
            })
        );
    }

    #[tokio::test]
    async fn the_settings_page_keeps_the_additional_host_candidates_set_over_gui_ipc() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;
        let candidates = vec![IpAddr::from([192, 168, 2, 1])];

        let response = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::SetAdditionalHostCandidates(
                candidates.clone(),
            ))
            .await;
        let applied = mock_tunnel.rx_set_additional_host_candidates().await;
        test_controller
            .ctrl_tx
            .send(ControllerRequest::ApplyLogFilter("debug".to_owned()))
            .await
            .unwrap();
        let saved = mock_tunnel.rx_patch_advanced_settings().await;
        let listed = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::ListAdditionalHostCandidates)
            .await;

        assert_eq!(response, Ok(gui_ipc_msg::ServerMsg::Ack));
        assert_eq!(applied, candidates);
        assert_eq!(saved.log_filter.as_deref(), Some("debug"));
        assert_eq!(
            listed,
            Ok(gui_ipc_msg::ServerMsg::AdditionalHostCandidates(candidates))
        );
    }

    #[tokio::test]
    async fn connects_with_the_supplied_token_over_gui_ipc() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        let (mut rx, mut tx) = test_controller.gui_ipc_connect().await;
        tx.send(&gui_ipc_msg::ClientMsg::Connect {
            token: Some(SecretString::from("cli-token")),
        })
        .await
        .unwrap();

        let token = mock_tunnel.rx_connect().await;
        assert_eq!(token.expose_secret(), "cli-token");
        assert!(
            rx.next().now_or_never().is_none(),
            "the reply must wait for the tunnel"
        );

        let original = test_controller
            .wait_integration(|i| i.signed_in_with.last()?.clone())
            .await;
        let changed = canned_advanced_settings();
        mock_tunnel
            .send_advanced_settings_applied(Ok(changed.clone()))
            .await;
        test_controller
            .wait_integration(|i| (i.advanced_settings.last() == Some(&changed)).then_some(()))
            .await;
        // The Windows GUI pipe server cannot accept concurrent clients.
        #[cfg(unix)]
        {
            let stale_callback =
                "firezone://handle_client_sign_in_callback/?fragment=stale&state=stale"
                    .parse()
                    .unwrap();
            assert_eq!(
                test_controller
                    .gui_ipc_request(gui_ipc_msg::ClientMsg::Deeplink(stale_callback))
                    .await,
                Ok(gui_ipc_msg::ServerMsg::Ack)
            );
        }
        assert_eq!(
            test_controller.integration().signed_in_with.last(),
            Some(&Some(original.clone()))
        );

        mock_tunnel.send_connect_ok().await;
        mock_tunnel.send_resources(vec![dns_resource_foo()]).await;

        let response = rx.next().await.unwrap().unwrap();
        assert_eq!(response, Ok(gui_ipc_msg::ServerMsg::Ack));
        // The first resource list also pushes the internet-resource state.
        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::SetInternetResourceState(false)),
            "expected `SetInternetResourceState(false)` but got {msg:?}"
        );

        let response = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::Disconnect)
            .await;
        assert_eq!(response, Ok(gui_ipc_msg::ServerMsg::Ack));
        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::Disconnect),
            "expected `Disconnect` but got {msg:?}"
        );
        let (_rx, mut tx) = test_controller.gui_ipc_connect().await;
        tx.send(&gui_ipc_msg::ClientMsg::Connect { token: None })
            .await
            .unwrap();
        let service::ClientMsg::Connect { token, api_url, .. } = mock_tunnel.next_msg().await
        else {
            panic!("expected the accepted CLI token to reconnect");
        };
        assert_eq!(token.expose_secret(), "cli-token");
        assert_eq!(api_url, original.api_url);
    }

    #[tokio::test]
    async fn connect_over_gui_ipc_relays_the_portals_rejection() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;
        test_controller.sign_in().await;
        let browser_token = mock_tunnel.rx_connect().await;
        mock_tunnel.send_connect_ok().await;
        mock_tunnel.send_resources(vec![dns_resource_foo()]).await;
        test_controller
            .wait_integration(|i| i.nth_notification(0))
            .await;
        // The first resource list also pushes the internet-resource state.
        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::SetInternetResourceState(false)),
            "expected `SetInternetResourceState(false)` but got {msg:?}"
        );

        let response = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::Disconnect)
            .await;
        assert_eq!(response, Ok(gui_ipc_msg::ServerMsg::Ack));
        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::Disconnect),
            "expected `Disconnect` but got {msg:?}"
        );

        let browser_settings = test_controller
            .integration()
            .signed_in_with
            .last()
            .unwrap()
            .clone()
            .unwrap();
        let changed = canned_advanced_settings();
        mock_tunnel
            .send_advanced_settings_applied(Ok(changed.clone()))
            .await;
        test_controller
            .wait_integration(|i| (i.advanced_settings.last() == Some(&changed)).then_some(()))
            .await;

        let (mut rx, mut tx) = test_controller.gui_ipc_connect().await;
        tx.send(&gui_ipc_msg::ClientMsg::Connect {
            token: Some(SecretString::from("cli-token")),
        })
        .await
        .unwrap();
        let _token = mock_tunnel.rx_connect().await;

        mock_tunnel.send_connect_err("invalid token").await;

        let response = rx.next().await.unwrap().unwrap();
        assert_eq!(
            response,
            Err(gui_ipc_msg::ServerError::Other("invalid token".to_owned()))
        );
        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::Disconnect),
            "expected `Disconnect` but got {msg:?}"
        );

        let (_rx, mut tx) = test_controller.gui_ipc_connect().await;
        tx.send(&gui_ipc_msg::ClientMsg::Connect { token: None })
            .await
            .unwrap();
        let service::ClientMsg::Connect {
            token: stored_token,
            api_url,
            ..
        } = mock_tunnel.next_msg().await
        else {
            panic!("expected a reconnect with the original token");
        };
        assert_eq!(stored_token.expose_secret(), browser_token.expose_secret());
        assert_eq!(api_url, browser_settings.api_url.clone());
        assert_eq!(
            test_controller.integration().signed_in_with.last(),
            Some(&Some(browser_settings))
        );
    }

    #[tokio::test]
    async fn rejected_cli_token_preserves_pending_browser_sign_in() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;
        let callback = test_controller.begin_sign_in().await;
        let original = test_controller
            .wait_integration(|i| i.signed_in_with.last()?.clone())
            .await;
        let changed = canned_advanced_settings();
        mock_tunnel
            .send_advanced_settings_applied(Ok(changed.clone()))
            .await;
        test_controller
            .wait_integration(|i| (i.advanced_settings.last() == Some(&changed)).then_some(()))
            .await;

        let (mut rx, mut tx) = test_controller.gui_ipc_connect().await;
        tx.send(&gui_ipc_msg::ClientMsg::Connect {
            token: Some(SecretString::from("invalid-cli-token")),
        })
        .await
        .unwrap();
        let _ = mock_tunnel.rx_connect().await;
        mock_tunnel.send_connect_err("invalid token").await;
        assert_eq!(
            rx.next().await.unwrap().unwrap(),
            Err(gui_ipc_msg::ServerError::Other("invalid token".to_owned()))
        );
        assert!(matches!(
            mock_tunnel.next_msg().await,
            service::ClientMsg::Disconnect
        ));

        assert_eq!(
            test_controller
                .gui_ipc_request(gui_ipc_msg::ClientMsg::Deeplink(callback))
                .await,
            Ok(gui_ipc_msg::ServerMsg::Ack)
        );
        let service::ClientMsg::Connect { api_url, .. } = mock_tunnel.next_msg().await else {
            panic!("expected the original browser flow to connect");
        };
        assert_eq!(api_url, original.api_url);
    }

    #[tokio::test]
    async fn disconnect_over_gui_ipc_keeps_the_token() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;
        test_controller.sign_in().await;
        mock_tunnel.start_ok().await;

        let response = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::Disconnect)
            .await;

        assert_eq!(response, Ok(gui_ipc_msg::ServerMsg::Ack));
        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::Disconnect),
            "expected `Disconnect` but got {msg:?}"
        );
        let (_rx, mut tx) = test_controller.gui_ipc_connect().await;
        tx.send(&gui_ipc_msg::ClientMsg::Connect { token: None })
            .await
            .unwrap();
        let _stored_token = mock_tunnel.rx_connect().await;
    }

    #[tokio::test]
    async fn reports_status_over_gui_ipc() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        let response = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::Status)
            .await;
        assert_eq!(
            response,
            Ok(gui_ipc_msg::ServerMsg::Status(
                gui_ipc_msg::TunnelStatus::Disconnected
            ))
        );

        test_controller.sign_in().await;
        mock_tunnel.start_ok().await;
        mock_tunnel.send_connected_to_portal("firezone").await;
        mock_tunnel.send_resources(vec![dns_resource_foo()]).await;
        test_controller
            .wait_integration(|i| i.nth_notification(0))
            .await;

        let response = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::Status)
            .await;
        assert_eq!(
            response,
            Ok(gui_ipc_msg::ServerMsg::Status(
                gui_ipc_msg::TunnelStatus::Connected {
                    account_slug: Some("firezone".to_owned()),
                    actor_name: Some("Foo Bar".to_owned()),
                }
            ))
        );
    }

    #[tokio::test]
    async fn signs_out_over_gui_ipc() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;

        boot_tunnel(
            &mut test_controller,
            &mut mock_tunnel,
            vec![dns_resource_foo()],
        )
        .await;
        test_controller
            .wait_integration(|i| i.nth_notification(0))
            .await;

        // The first resource list also pushes the internet-resource state.
        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::SetInternetResourceState(false)),
            "expected `SetInternetResourceState(false)` but got {msg:?}"
        );

        let response = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::SignOut)
            .await;
        assert_eq!(response, Ok(gui_ipc_msg::ServerMsg::Ack));

        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::Disconnect),
            "expected `Disconnect` but got {msg:?}"
        );

        let response = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::Status)
            .await;
        assert_eq!(
            response,
            Ok(gui_ipc_msg::ServerMsg::Status(
                gui_ipc_msg::TunnelStatus::Disconnected
            ))
        );
    }

    #[tokio::test]
    async fn shows_sign_in_notification_on_first_resources() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;

        boot_tunnel(
            &mut test_controller,
            &mut mock_tunnel,
            vec![dns_resource_foo()],
        )
        .await;

        let (title, body) = test_controller
            .wait_integration(|i| i.nth_notification(0))
            .await;
        assert_eq!(title, "Firezone connected");
        assert_eq!(body, "You are now signed in and able to access resources.");

        mock_tunnel.send_resources(vec![dns_resource_foo()]).await;

        tokio::time::sleep(Duration::from_millis(500)).await;
        assert_eq!(
            test_controller.integration().notifications.len(),
            1,
            "should not show repeated notifications"
        );
    }

    #[tokio::test]
    async fn shows_update_notification() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        let release = updates::Release {
            download_url: Some(
                Url::parse("https://www.firezone.dev/dl/firezone-client-gui-windows/1.99.0/x86_64")
                    .unwrap(),
            ),
            version: semver::Version::new(1, 99, 0),
        };
        mock_tunnel
            .tx
            .send(&service::ServerMsg::UpdateReady(Some(release.clone())))
            .await
            .unwrap();

        let shown = test_controller
            .wait_integration(|i| i.update_notifications.first().cloned())
            .await;
        assert_eq!(shown, release);
    }

    #[tokio::test]
    async fn installs_the_pending_update_after_a_failure() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;
        mock_tunnel
            .tx
            .send(&service::ServerMsg::UpdateReady(Some(updates::Release {
                download_url: None,
                version: semver::Version::new(1, 99, 0),
            })))
            .await
            .unwrap();
        test_controller
            .wait_integration(|i| i.update_notifications.first().cloned())
            .await;

        test_controller
            .ctrl_tx
            .send(ControllerRequest::SystemTrayMenu(
                system_tray::Event::InstallUpdate,
            ))
            .await
            .unwrap();
        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::InstallUpdate),
            "expected `InstallUpdate` but got {msg:?}"
        );

        mock_tunnel
            .tx
            .send(&service::ServerMsg::InstallUpdateFailed("Boom".to_owned()))
            .await
            .unwrap();
        test_controller
            .wait_integration(|i| {
                i.notifications
                    .contains(&("Failed to install update".to_owned(), "Boom".to_owned()))
                    .then_some(())
            })
            .await;

        test_controller
            .ctrl_tx
            .send(ControllerRequest::SystemTrayMenu(
                system_tray::Event::InstallUpdate,
            ))
            .await
            .unwrap();
        mock_tunnel.next_msg().await;
        mock_tunnel
            .tx
            .send(&service::ServerMsg::InstallUpdateStaged)
            .await
            .unwrap();
        let version = test_controller
            .wait_integration(|i| i.update_progress.first().cloned())
            .await;
        assert_eq!(version, Some(semver::Version::new(1, 99, 0)));
    }

    #[tokio::test]
    async fn installs_the_pending_update_on_quit() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;
        mock_tunnel
            .tx
            .send(&service::ServerMsg::UpdateReady(Some(updates::Release {
                download_url: None,
                version: semver::Version::new(1, 99, 0),
            })))
            .await
            .unwrap();
        test_controller
            .wait_integration(|i| i.update_notifications.first().cloned())
            .await;

        test_controller
            .ctrl_tx
            .send(ControllerRequest::SystemTrayMenu(system_tray::Event::Quit))
            .await
            .unwrap();
        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::InstallUpdate),
            "expected `InstallUpdate` but got {msg:?}"
        );
        mock_tunnel
            .tx
            .send(&service::ServerMsg::InstallUpdateStaged)
            .await
            .unwrap();
        let msg = mock_tunnel.next_msg().await;
        assert!(
            matches!(msg, service::ClientMsg::Disconnect),
            "expected `Disconnect` but got {msg:?}"
        );
        mock_tunnel
            .tx
            .send(&service::ServerMsg::DisconnectedGracefully)
            .await
            .unwrap();

        (&mut test_controller.join_handle).await.unwrap().unwrap();
        assert!(test_controller.integration().update_progress.is_empty());
    }

    #[tokio::test]
    async fn tells_the_user_that_firezone_was_updated() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test_with_settings(GeneralSettings {
            last_version: Some(semver::Version::new(0, 0, 1)),
            ..Default::default()
        });
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        let body = test_controller
            .wait_integration(|i| {
                i.notifications
                    .iter()
                    .find(|(title, _)| title == "Firezone updated")
                    .map(|(_, body)| body.clone())
            })
            .await;
        assert_eq!(
            body,
            format!("Firezone was updated to {}.", env!("CARGO_PKG_VERSION"))
        );
    }

    #[tokio::test]
    async fn shows_offline_gateway_notification() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;

        let resource_foo = dns_resource_foo();
        boot_tunnel(
            &mut test_controller,
            &mut mock_tunnel,
            vec![resource_foo.clone()],
        )
        .await;

        // Trigger offline notification for resource
        mock_tunnel
            .send_all_gateways_offline(resource_foo.id())
            .await;

        let (title, body) = test_controller
            .wait_integration(|i| i.nth_notification(1))
            .await;
        assert_eq!(title, "Failed to connect to 'foo.example.com'");
        assert_eq!(
            body,
            "All Gateways in the site 'Example Site' are offline. Contact your administrator to resolve this issue."
        );
    }

    #[tokio::test]
    async fn shows_gateway_version_mismatch_notification() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;

        let resource_foo = dns_resource_foo();
        boot_tunnel(
            &mut test_controller,
            &mut mock_tunnel,
            vec![resource_foo.clone()],
        )
        .await;

        // Trigger offline notification for resource
        mock_tunnel
            .send_gateway_version_mismatch(resource_foo.id())
            .await;

        let (title, body) = test_controller
            .wait_integration(|i| i.nth_notification(1))
            .await;
        assert_eq!(title, "Failed to connect to 'foo.example.com'");
        assert_eq!(
            body,
            "Your Firezone Client is incompatible with all Gateways in the site 'Example Site'. Please update your Client to the latest version and contact your administrator if the issue persists."
        );
    }

    #[tokio::test]
    async fn shows_disconnect_notification() {
        let _guard = logging::test("debug");

        for (requires_sign_in, expected_title) in [
            (true, "Your Firezone session has ended"),
            (false, "Firezone disconnected"),
        ] {
            let mut test_controller = Controller::start_for_test();
            let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
            boot_tunnel(
                &mut test_controller,
                &mut mock_tunnel,
                vec![dns_resource_foo()],
            )
            .await;

            mock_tunnel
                .send_on_disconnect("Reason for the disconnect", requires_sign_in)
                .await;

            let (title, body) = test_controller
                .wait_integration(|i| i.nth_notification(1))
                .await;
            assert_eq!(title, expected_title);
            assert_eq!(body, "Reason for the disconnect");
        }
    }

    #[tokio::test]
    async fn no_legacy_skips_migration() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;

        mock_tunnel.send_hello().await;

        // Without a legacy file, no `ApplyAdvancedSettings` should be sent.
        let rx = tokio::time::timeout(
            Duration::from_millis(200),
            mock_tunnel.rx_apply_advanced_settings(),
        )
        .await;
        assert!(rx.is_err(), "unexpected migration apply: {rx:?}");
    }

    #[tokio::test]
    async fn legacy_present_sends_apply() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;

        let canned = canned_advanced_settings();
        std::fs::write(
            &test_controller.legacy_advanced_settings_path,
            serde_json::to_string(&canned).unwrap(),
        )
        .unwrap();

        mock_tunnel.send_hello().await;

        let migrated = mock_tunnel.rx_apply_advanced_settings().await;
        assert_eq!(migrated, canned);
    }

    #[tokio::test]
    async fn legacy_auth_base_url_sends_apply() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;

        std::fs::write(
            &test_controller.legacy_advanced_settings_path,
            r#"{"auth_base_url":"https://example.com/","api_url":"wss://example.com/","favorite_resources":[],"internet_resource_enabled":null,"log_filter":"info"}"#,
        )
        .unwrap();

        mock_tunnel.send_hello().await;

        let migrated = mock_tunnel.rx_apply_advanced_settings().await;
        assert_eq!(migrated.auth_url.as_str(), "https://example.com/");
        assert_eq!(migrated.api_url.as_str(), "wss://example.com/");
        assert_eq!(migrated.log_filter, "info");
    }

    #[tokio::test]
    async fn apply_ok_deletes_legacy() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;

        let canned = canned_advanced_settings();
        std::fs::write(
            &test_controller.legacy_advanced_settings_path,
            serde_json::to_string(&canned).unwrap(),
        )
        .unwrap();

        mock_tunnel.send_hello().await;
        let _ = mock_tunnel.rx_apply_advanced_settings().await;
        mock_tunnel.send_advanced_settings_applied(Ok(canned)).await;

        test_controller
            .wait_integration(|i| (!i.advanced_settings.is_empty()).then_some(()))
            .await;
        assert!(
            !test_controller.legacy_advanced_settings_path.exists(),
            "legacy file should have been deleted"
        );
    }

    #[tokio::test]
    async fn read_failure_skips_migration() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;

        // Unparsable contents: `try_migrate_advanced_settings` must surface an
        // error which the caller logs without sending an apply.
        std::fs::write(
            &test_controller.legacy_advanced_settings_path,
            "not valid json",
        )
        .unwrap();

        mock_tunnel.send_hello().await;

        let rx = tokio::time::timeout(
            Duration::from_millis(200),
            mock_tunnel.rx_apply_advanced_settings(),
        )
        .await;
        assert!(rx.is_err(), "unexpected migration apply: {rx:?}");
    }

    #[tokio::test]
    async fn apply_err_keeps_legacy() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;

        let canned = canned_advanced_settings();
        std::fs::write(
            &test_controller.legacy_advanced_settings_path,
            serde_json::to_string(&canned).unwrap(),
        )
        .unwrap();

        mock_tunnel.send_hello().await;
        let _ = mock_tunnel.rx_apply_advanced_settings().await;
        mock_tunnel
            .send_advanced_settings_applied(Err("rejected".to_owned()))
            .await;

        test_controller
            .wait_integration(|i| i.nth_notification(0))
            .await;
        assert!(
            test_controller.legacy_advanced_settings_path.exists(),
            "legacy file should remain after failed apply"
        );
    }

    #[tokio::test]
    async fn migration_overrides_hello_defaults() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;

        let canned = canned_advanced_settings();
        assert_ne!(canned, AdvancedSettings::default());

        std::fs::write(
            &test_controller.legacy_advanced_settings_path,
            serde_json::to_string(&canned).unwrap(),
        )
        .unwrap();

        // Hello carries defaults; the migration apply must still propagate the
        // pre-existing user values, not the service-side defaults.
        mock_tunnel.send_hello().await;

        let migrated = mock_tunnel.rx_apply_advanced_settings().await;
        assert_eq!(migrated, canned);
        test_controller
            .ctrl_tx
            .send(ControllerRequest::SignIn)
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(test_controller.integration().opened_urls.is_empty());

        mock_tunnel
            .send_advanced_settings_applied(Ok(canned.clone()))
            .await;
        let opened = test_controller
            .wait_integration(|i| i.opened_urls.first().cloned())
            .await;
        assert!(opened.starts_with(canned.auth_url.as_str()));
        let callback = Url::parse(&opened).unwrap();
        let state = callback
            .query_pairs()
            .find_map(|(key, value)| (key == "state").then_some(value))
            .unwrap();
        let callback = format!(
            "firezone-fd0020211111://handle_client_sign_in_callback?fragment=fragment&state={state}"
        )
        .parse()
        .unwrap();
        let _ = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::Deeplink(callback))
            .await;
        let service::ClientMsg::Connect { api_url, .. } = mock_tunnel.next_msg().await else {
            panic!("expected connect after migration");
        };
        assert_eq!(api_url, canned.api_url);
    }

    #[tokio::test]
    async fn apply_log_filter_keeps_the_saved_urls() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;

        mock_tunnel.send_hello().await;
        test_controller
            .ctrl_tx
            .send(ControllerRequest::ApplyLogFilter("trace".to_owned()))
            .await
            .unwrap();

        let applied = mock_tunnel.rx_patch_advanced_settings().await;
        assert_eq!(
            applied,
            AdvancedSettingsPatch {
                log_filter: Some("trace".to_owned()),
                ..Default::default()
            }
        );
    }

    #[tokio::test]
    async fn independent_settings_edits_do_not_wait_for_service_replies() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        for form in [
            ClientSettingsForm {
                control_plane: Some(crate::settings::ControlPlane::Custom),
                auth_url: Some("https://auth.example.com".to_owned()),
                ..Default::default()
            },
            ClientSettingsForm {
                control_plane: Some(crate::settings::ControlPlane::Custom),
                api_url: Some("wss://api.example.com".to_owned()),
                ..Default::default()
            },
            ClientSettingsForm {
                start_minimized: Some(false),
                ..Default::default()
            },
        ] {
            test_controller
                .ctrl_tx
                .send(ControllerRequest::ApplyClientSettings(Box::new(form)))
                .await
                .unwrap();
        }
        test_controller
            .ctrl_tx
            .send(ControllerRequest::ApplyLogFilter("trace".to_owned()))
            .await
            .unwrap();
        test_controller
            .ctrl_tx
            .send(ControllerRequest::OpenTrayMenu)
            .await
            .unwrap();

        let auth = mock_tunnel.rx_patch_advanced_settings().await;
        assert_eq!(
            auth.auth_url.as_ref().unwrap().as_str(),
            "https://auth.example.com/"
        );
        assert!(auth.api_url.is_none());
        assert!(auth.log_filter.is_none());
        let api = mock_tunnel.rx_patch_advanced_settings().await;
        assert_eq!(
            api.api_url.as_ref().unwrap().as_str(),
            "wss://api.example.com/"
        );
        assert!(api.auth_url.is_none());
        assert!(api.log_filter.is_none());
        let filter = mock_tunnel.rx_patch_advanced_settings().await;
        assert_eq!(filter.log_filter.as_deref(), Some("trace"));
        assert!(filter.auth_url.is_none());
        assert!(filter.api_url.is_none());
        test_controller
            .wait_integration(|integration| {
                let general = integration.general_settings.last()?;
                (!general.start_minimized && !integration.tray_menu_opens.is_empty()).then_some(())
            })
            .await;
        let integration = test_controller.integration();
        let saved = integration.general_settings.last().unwrap();
        assert_eq!(
            saved.custom_auth_url.as_ref().unwrap().as_str(),
            "https://auth.example.com/"
        );
        assert_eq!(
            saved.custom_api_url.as_ref().unwrap().as_str(),
            "wss://api.example.com/"
        );
    }

    #[tokio::test]
    async fn browser_region_updates_control_plane_without_overwriting_other_settings() {
        let _guard = logging::test("debug");
        for (region, control_plane, mdm_settings) in [
            ("us", ControlPlane::CloudUs, MdmSettings::default()),
            (
                "eu",
                ControlPlane::CloudEu,
                MdmSettings {
                    api_url: Some("wss://managed.example.com/".parse().unwrap()),
                    ..Default::default()
                },
            ),
        ] {
            let general_settings = GeneralSettings {
                account_slug: Some("original".to_owned()),
                custom_auth_url: Some("https://custom.example.com/".parse().unwrap()),
                custom_api_url: Some("wss://custom.example.com/".parse().unwrap()),
                ..Default::default()
            };
            let mut test_controller =
                Controller::start_for_test_with_settings(general_settings.clone());
            let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
            mock_tunnel
                .tx
                .send(&service::ServerMsg::Hello {
                    firezone_id: "test-firezone-id".to_owned(),
                    advanced_settings: AdvancedSettings::default(),
                    mdm_settings: mdm_settings.clone(),
                    x509_certificate: Ok(None),
                    update_ready: None,
                })
                .await
                .unwrap();
            let mut callback = test_controller.begin_sign_in().await;
            callback.query_pairs_mut().append_pair("region", region);
            let response = test_controller
                .gui_ipc_request(gui_ipc_msg::ClientMsg::Deeplink(callback))
                .await;
            assert_eq!(response, Ok(gui_ipc_msg::ServerMsg::Ack));

            let (auth_url, api_url) = control_plane.urls().unwrap();
            let patch = mock_tunnel.rx_patch_advanced_settings().await;
            assert_eq!(patch.auth_url, Some(auth_url.clone()));
            assert_eq!(
                patch.api_url,
                mdm_settings.api_url.is_none().then_some(api_url.clone())
            );
            assert!(patch.log_filter.is_none());
            let service::ClientMsg::Connect {
                api_url: connected_api,
                ..
            } = mock_tunnel.next_msg().await
            else {
                panic!("expected a connection after saving the region");
            };
            let effective_api = mdm_settings.api_url.unwrap_or(api_url);
            assert_eq!(connected_api, effective_api);
            let integration = test_controller.integration();
            assert_eq!(
                integration.signed_in_with.last(),
                Some(&Some(SignInSettings {
                    account_slug: general_settings.account_slug.clone(),
                    auth_url,
                    api_url: effective_api,
                }))
            );
            let saved = integration.general_settings.last().unwrap();
            assert_eq!(saved.account_slug, general_settings.account_slug);
            assert_eq!(saved.custom_auth_url, general_settings.custom_auth_url);
            assert_eq!(saved.custom_api_url, general_settings.custom_api_url);
        }
    }

    #[tokio::test]
    async fn sign_in_settings_stay_frozen_from_browser_start_until_sign_out() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;
        let mut callback = test_controller.begin_sign_in().await;
        callback.query_pairs_mut().append_pair("region", "unknown");
        let original = test_controller
            .integration()
            .signed_in_with
            .last()
            .unwrap()
            .clone()
            .unwrap();

        test_controller
            .ctrl_tx
            .send(ControllerRequest::ApplyClientSettings(Box::new(
                ClientSettingsForm {
                    account_slug: Some("other".to_owned()),
                    control_plane: Some(crate::settings::ControlPlane::CloudEu),
                    ..Default::default()
                },
            )))
            .await
            .unwrap();
        let patch = mock_tunnel.rx_patch_advanced_settings().await;
        let changed = patch.apply(AdvancedSettings::default());
        mock_tunnel
            .send_advanced_settings_applied(Ok(changed.clone()))
            .await;
        test_controller
            .wait_integration(|i| (i.advanced_settings.last() == Some(&changed)).then_some(()))
            .await;

        let ack = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::Deeplink(callback))
            .await;
        assert_eq!(ack, Ok(gui_ipc_msg::ServerMsg::Ack));
        let service::ClientMsg::Connect { api_url, .. } = mock_tunnel.next_msg().await else {
            panic!("expected the browser flow to connect");
        };
        assert_eq!(api_url, original.api_url);
        assert!(test_controller.integration().notifications.is_empty());

        let _ = test_controller
            .gui_ipc_request(gui_ipc_msg::ClientMsg::SignOut)
            .await;
        assert!(matches!(
            mock_tunnel.next_msg().await,
            service::ClientMsg::Disconnect
        ));
        test_controller.sign_in().await;
        let service::ClientMsg::Connect { api_url, .. } = mock_tunnel.next_msg().await else {
            panic!("expected a new sign-in after sign-out");
        };
        assert_eq!(api_url, changed.api_url);
        let integration = test_controller.integration();
        let latest = integration.signed_in_with.last().unwrap().as_ref().unwrap();
        assert_eq!(latest.account_slug.as_deref(), Some("other"));
        assert_eq!(latest.auth_url, changed.auth_url);
    }

    #[tokio::test]
    async fn remembers_what_the_session_signed_in_with_until_sign_out() {
        let _guard = logging::test("debug");
        let mut test_controller = Controller::start_for_test();
        let mut mock_tunnel = test_controller.tunnel_service_ipc_accept().await;
        mock_tunnel.send_hello().await;

        test_controller.sign_in().await;
        let signed_in_with = test_controller
            .wait_integration(|i| i.signed_in_with.last()?.clone())
            .await;
        assert_eq!(
            signed_in_with,
            SignInSettings {
                account_slug: None,
                auth_url: AdvancedSettings::default().auth_url,
                api_url: AdvancedSettings::default().api_url,
            }
        );

        test_controller
            .ctrl_tx
            .send(ControllerRequest::ApplyClientSettings(Box::new(
                ClientSettingsForm {
                    account_slug: Some("other".to_owned()),
                    ..Default::default()
                },
            )))
            .await
            .unwrap();
        test_controller
            .wait_integration(|i| {
                i.general_settings
                    .last()
                    .filter(|s| s.account_slug.as_deref() == Some("other"))
                    .cloned()
            })
            .await;
        assert_eq!(
            test_controller.integration().signed_in_with.last(),
            Some(&Some(signed_in_with))
        );

        test_controller
            .ctrl_tx
            .send(ControllerRequest::SignOut)
            .await
            .unwrap();
        test_controller
            .wait_integration(|i| i.signed_in_with.last()?.is_none().then_some(()))
            .await;
    }

    async fn boot_tunnel(
        test_controller: &mut TestController,
        mock_tunnel: &mut MockTunnel,
        resources: Vec<ResourceView>,
    ) {
        mock_tunnel.send_hello().await;
        test_controller.sign_in().await;
        mock_tunnel.start_ok().await;
        mock_tunnel.send_resources(resources).await;
    }

    fn canned_advanced_settings() -> AdvancedSettings {
        AdvancedSettings {
            auth_url: Url::parse("https://canned.example.com").unwrap(),
            api_url: Url::parse("wss://canned.api.example.com/").unwrap(),
            log_filter: "trace".to_owned(),
            additional_host_candidates: Vec::default(),
        }
    }

    struct TestController {
        join_handle: tokio::task::JoinHandle<Result<()>>,
        tunnel_server: ipc::Server,
        ctrl_tx: mpsc::Sender<ControllerRequest>,
        integration: Arc<Mutex<MockIntegration>>,
        gui_id: u32,
        legacy_advanced_settings_path: PathBuf,
        _settings_dir: tempfile::TempDir,
    }

    impl TestController {
        async fn tunnel_service_ipc_accept(&mut self) -> MockTunnel {
            let (rx, tx, _pid) = self
                .tunnel_server
                .next_client_split::<service::ClientMsg, service::ServerMsg>()
                .await
                .unwrap();

            MockTunnel { rx, tx }
        }

        async fn gui_ipc_connect(
            &mut self,
        ) -> (
            ipc::ClientRead<Result<gui_ipc_msg::ServerMsg, gui_ipc_msg::ServerError>>,
            ipc::ClientWrite<gui_ipc_msg::ClientMsg>,
        ) {
            // The pipe only exists once the eventloop reaches its first
            // `next_client`, which two attempts can miss on a busy runner.
            ipc::connect(SocketId::Test(self.gui_id), ipc::ConnectOptions::default())
                .await
                .unwrap()
        }

        async fn gui_ipc_request(
            &mut self,
            msg: gui_ipc_msg::ClientMsg,
        ) -> Result<gui_ipc_msg::ServerMsg, gui_ipc_msg::ServerError> {
            let (mut rx, mut tx) = self.gui_ipc_connect().await;
            tx.send(&msg).await.unwrap();

            rx.next().await.unwrap().unwrap()
        }

        async fn sign_in(&mut self) {
            let callback = self.begin_sign_in().await;
            let ack = self
                .gui_ipc_request(gui_ipc_msg::ClientMsg::Deeplink(callback))
                .await;
            assert_eq!(ack, Ok(gui_ipc_msg::ServerMsg::Ack));
        }

        async fn begin_sign_in(&mut self) -> Url {
            let previous = self.integration().opened_urls.len();
            self.ctrl_tx.send(ControllerRequest::SignIn).await.unwrap();

            let opened_url = self
                .wait_integration(|i| i.opened_urls.get(previous).cloned())
                .await;
            let url = Url::parse(&opened_url).unwrap();
            let state = url
                .query_pairs()
                .find_map(|(key, value)| (key == "state").then_some(value))
                .unwrap();

            format!("firezone-fd0020211111://handle_client_sign_in_callback?account_name=Firezone&account_slug=firezone&actor_name=Foo+Bar&fragment=a_very_secret_string&identity_provider_identifier=1234&state={state}").parse().unwrap()
        }

        fn integration(&self) -> MutexGuard<'_, MockIntegration> {
            self.integration.lock()
        }

        async fn wait_integration<R>(&self, extract: impl Fn(&MockIntegration) -> Option<R>) -> R {
            let start = Instant::now();

            while start.elapsed() < Duration::from_secs(1) {
                let Some(val) = extract(&self.integration()) else {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                    continue;
                };

                return val;
            }

            panic!("Timeout while waiting for `MockIntegration` to change")
        }
    }

    #[derive(Default)]
    struct MockIntegration {
        sessions: Vec<SessionViewModel>,
        mdm_settings: Vec<MdmSettings>,
        general_settings: Vec<GeneralSettings>,
        developer_settings: Vec<DeveloperSettingsViewModel>,
        signed_in_with: Vec<Option<SignInSettings>>,
        advanced_settings: Vec<AdvancedSettings>,
        file_counts: Vec<FileCount>,
        x509: Vec<Option<x509_keystore::ParsedCertificate>>,
        opened_urls: Vec<String>,
        tray_icons: Vec<system_tray::Icon>,
        tray_states: Vec<system_tray::AppState>,
        notifications: Vec<(String, String)>,
        update_notifications: Vec<updates::Release>,
        update_progress: Vec<Option<semver::Version>>,
        window_visibilities: Vec<bool>,
        shown_overview_page: Vec<SessionViewModel>,
        shown_settings_page: Vec<(MdmSettings, GeneralSettings, AdvancedSettings)>,
        shown_about_page: Vec<()>,
        tray_menu_opens: Vec<()>,
        tray_menu_closes: Vec<()>,
    }

    impl MockIntegration {
        fn nth_notification(&self, idx: usize) -> Option<(String, String)> {
            self.notifications.get(idx).cloned()
        }
    }

    impl GuiIntegration for Arc<Mutex<MockIntegration>> {
        fn notify_session_changed(&self, session: &SessionViewModel) -> Result<()> {
            self.lock().sessions.push(session.clone());

            Ok(())
        }

        fn notify_settings_changed(
            &self,
            mdm_settings: MdmSettings,
            general_settings: GeneralSettings,
            advanced_settings: AdvancedSettings,
            signed_in_with: Option<SignInSettings>,
        ) -> Result<()> {
            let mut guard = self.lock();

            guard.mdm_settings.push(mdm_settings);
            guard.general_settings.push(general_settings);
            guard.signed_in_with.push(signed_in_with);
            guard.advanced_settings.push(advanced_settings);

            Ok(())
        }

        fn notify_developer_settings_changed(
            &self,
            settings: DeveloperSettingsViewModel,
        ) -> Result<()> {
            self.lock().developer_settings.push(settings);

            Ok(())
        }

        fn notify_logs_recounted(&self, file_count: &FileCount) -> Result<()> {
            self.lock().file_counts.push(file_count.clone());

            Ok(())
        }

        fn notify_device_trust_changed(
            &self,
            certificate: Option<&x509_keystore::ParsedCertificate>,
        ) -> Result<()> {
            self.lock().x509.push(certificate.cloned());

            Ok(())
        }

        fn open_url<P: AsRef<str>>(&self, url: P) -> Result<()> {
            self.lock().opened_urls.push(url.as_ref().to_owned());

            Ok(())
        }

        fn set_tray_icon(&mut self, icon: system_tray::Icon) {
            self.lock().tray_icons.push(icon);
        }

        fn set_tray_menu(&mut self, app_state: system_tray::AppState) {
            self.lock().tray_states.push(app_state);
        }

        fn open_tray_menu(&self) -> Result<()> {
            self.lock().tray_menu_opens.push(());

            Ok(())
        }

        fn close_tray_menu(&self) -> Result<()> {
            self.lock().tray_menu_closes.push(());

            Ok(())
        }

        fn show_notification(
            &self,
            title: impl Into<String>,
            body: impl Into<String>,
        ) -> Result<()> {
            self.lock().notifications.push((title.into(), body.into()));

            Ok(())
        }

        fn show_update_notification(&self, release: updates::Release) -> Result<()> {
            self.lock().update_notifications.push(release);

            Ok(())
        }

        fn show_update_progress(&self, version: Option<&semver::Version>) -> Result<()> {
            self.lock().update_progress.push(version.cloned());

            Ok(())
        }

        fn is_installer_running(&self) -> bool {
            false
        }

        fn set_window_visible(&self, visible: bool) -> Result<()> {
            self.lock().window_visibilities.push(visible);

            Ok(())
        }

        fn show_overview_page(&self, session: &SessionViewModel) -> Result<()> {
            self.lock().shown_overview_page.push(session.clone());

            Ok(())
        }

        fn show_settings_page(
            &self,
            mdm_settings: MdmSettings,
            general_settings: GeneralSettings,
            settings: AdvancedSettings,
            _signed_in_with: Option<SignInSettings>,
        ) -> Result<()> {
            self.lock()
                .shown_settings_page
                .push((mdm_settings, general_settings, settings));

            Ok(())
        }

        fn show_about_page(&self) -> Result<()> {
            self.lock().shown_about_page.push(());

            Ok(())
        }

        async fn save_general_settings(&self, _: &GeneralSettings) -> Result<()> {
            Ok(())
        }

        async fn save_developer_settings(&self, _: DeveloperSettings) -> Result<()> {
            Ok(())
        }
    }

    struct MockTunnel {
        rx: ipc::ServerRead<service::ClientMsg>,
        tx: ipc::ServerWrite<service::ServerMsg>,
    }

    impl MockTunnel {
        async fn send_hello(&mut self) {
            self.send_hello_with_x509(Ok(None)).await
        }

        async fn send_hello_with_x509(
            &mut self,
            x509_certificate: Result<
                Option<x509_keystore::ParsedCertificate>,
                x509_keystore::Error,
            >,
        ) {
            self.tx
                .send(&service::ServerMsg::Hello {
                    firezone_id: "test-firezone-id".to_owned(),
                    advanced_settings: AdvancedSettings::default(),
                    mdm_settings: MdmSettings::default(),
                    x509_certificate,
                    update_ready: None,
                })
                .await
                .unwrap();
        }

        /// The next message that is not the fire-and-forget keystore reload.
        async fn next_msg(&mut self) -> service::ClientMsg {
            loop {
                let msg = self.rx.next().await.unwrap().unwrap();

                if matches!(msg, service::ClientMsg::ReloadX509) {
                    continue;
                }

                return msg;
            }
        }

        /// Awaits the keystore reload the GUI sends for a shown window.
        async fn rx_reload_x509(&mut self) {
            let msg = self.rx.next().await.unwrap().unwrap();
            assert!(
                matches!(msg, service::ClientMsg::ReloadX509),
                "expected `ReloadX509` but got {msg:?}"
            );
        }

        async fn start_ok(&mut self) {
            let _ = self.rx_connect().await;
            self.send_connect_ok().await;
        }

        /// Awaits the next `Connect` and yields its browser-authentication token.
        async fn rx_connect(&mut self) -> SecretString {
            let msg = self.next_msg().await;
            let service::ClientMsg::Connect { token, .. } = msg else {
                panic!("expected `Connect` but got {msg:?}");
            };

            token
        }

        async fn send_connect_ok(&mut self) {
            self.tx
                .send(&service::ServerMsg::ConnectResult(Ok(())))
                .await
                .unwrap();
        }

        async fn send_connect_err(&mut self, error: &str) {
            self.tx
                .send(&service::ServerMsg::ConnectResult(Err(error.to_owned())))
                .await
                .unwrap();
        }

        async fn send_resources(&mut self, resources: Vec<ResourceView>) {
            self.tx
                .send(&service::ServerMsg::OnUpdateResources(resources))
                .await
                .unwrap();
        }

        async fn send_connected_to_portal(&mut self, account_slug: &str) {
            self.tx
                .send(&service::ServerMsg::ConnectedToPortal(ConnectedAs {
                    account_slug: account_slug.to_owned(),
                    actor_name: "Foo Bar".to_owned(),
                }))
                .await
                .unwrap();
        }

        async fn send_all_gateways_offline(&mut self, resource_id: ResourceId) {
            self.tx
                .send(&service::ServerMsg::AllGatewaysOffline { resource_id })
                .await
                .unwrap();
        }

        async fn send_gateway_version_mismatch(&mut self, resource_id: ResourceId) {
            self.tx
                .send(&service::ServerMsg::GatewayVersionMismatch { resource_id })
                .await
                .unwrap();
        }

        async fn send_on_disconnect(&mut self, user_msg: &str, requires_sign_in: bool) {
            self.tx
                .send(&service::ServerMsg::OnDisconnect {
                    user_msg: user_msg.to_owned(),
                    log_msg: "Diagnostics for the logs".to_owned(),
                    requires_sign_in,
                    is_user_facing: true,
                })
                .await
                .unwrap();
        }

        async fn rx_patch_advanced_settings(&mut self) -> AdvancedSettingsPatch {
            let msg = self.next_msg().await;
            let service::ClientMsg::PatchAdvancedSettings(patch) = msg else {
                panic!("expected `PatchAdvancedSettings` but got {msg:?}");
            };
            patch
        }

        async fn rx_apply_advanced_settings(&mut self) -> AdvancedSettings {
            let msg = self.next_msg().await;
            let service::ClientMsg::ApplyAdvancedSettings(s) = msg else {
                panic!("expected `ApplyAdvancedSettings` but got {msg:?}");
            };
            s
        }

        async fn send_advanced_settings_applied(
            &mut self,
            result: Result<AdvancedSettings, String>,
        ) {
            self.tx
                .send(&service::ServerMsg::AdvancedSettingsApplied(result))
                .await
                .unwrap();
        }

        async fn rx_set_additional_host_candidates(&mut self) -> Vec<IpAddr> {
            let msg = self.next_msg().await;
            let service::ClientMsg::SetAdditionalHostCandidates(ips) = msg else {
                panic!("expected `SetAdditionalHostCandidates` but got {msg:?}");
            };
            ips
        }
    }

    impl Controller<Arc<Mutex<MockIntegration>>> {
        fn start_for_test() -> TestController {
            Self::start_for_test_with_settings(GeneralSettings::default())
        }

        fn start_for_test_with_settings(general_settings: GeneralSettings) -> TestController {
            let tunnel_id = rand::random::<u32>();
            let gui_id = rand::random::<u32>();

            let tunnel_ipc_server = ipc::Server::new(SocketId::Test(tunnel_id)).unwrap();
            let gui_ipc_server = ipc::Server::new(SocketId::Test(gui_id)).unwrap();

            let settings_dir = tempfile::tempdir().unwrap();
            let legacy_advanced_settings_path = settings_dir.path().join("advanced_settings.json");

            let (ctrl_tx, ctrl_rx) = mpsc::channel(16);
            let (_, log_filter_reloader) = logging::try_filter::<()>("debug").unwrap();
            let integration = Arc::new(Mutex::new(MockIntegration::default()));

            let join_handle = tokio::spawn(Self::start(
                SocketId::Test(tunnel_id),
                integration.clone(),
                ctrl_rx,
                general_settings,
                DeveloperSettings::default(),
                legacy_advanced_settings_path.clone(),
                log_filter_reloader,
                false,
                gui_ipc_server,
            ));

            TestController {
                join_handle,
                integration,
                tunnel_server: tunnel_ipc_server,
                ctrl_tx,
                gui_id,
                legacy_advanced_settings_path,
                _settings_dir: settings_dir,
            }
        }
    }

    fn parsed_certificate() -> x509_keystore::ParsedCertificate {
        let claim = |value: Option<String>| x509_keystore::Claim { value, error: None };

        x509_keystore::ParsedCertificate {
            subject_cn: Some("dev.firezone.device-trust".to_owned()),
            subject: "CN=dev.firezone.device-trust".to_owned(),
            subject_alternative_names: vec![],
            mdm_device_id: claim(None),
            device_serial: claim(None),
            unrecognised_claims: vec![],
            issuer: "CN=Example Corp Issuing CA 1".to_owned(),
            serial: "01".to_owned(),
            has_client_auth_eku: true,
            digital_signature_allowed: true,
            checked_at_timestamp: Some(1_700_000_000),
            not_before: "Jan  1 00:00:00 2020 +00:00".to_owned(),
            not_before_timestamp: 1_577_836_800,
            not_after: "Dec 31 23:59:59 2049 +00:00".to_owned(),
            not_after_timestamp: 2_524_607_999,
            signing_algorithm: None,
            key_algorithm_oid: "1.2.840.113549.1.1.1".to_owned(),
            fingerprint: "90:E4:45:C9:E2:8E:8F:5B".to_owned(),
            der_bytes: 1024,
        }
    }

    fn dns_resource_foo() -> ResourceView {
        ResourceView::Dns(connlib_model::DnsResourceView {
            id: ResourceId::from_u128(1),
            address: "foo.example.com".to_owned(),
            name: "foo.example.com".to_owned(),
            address_description: None,
            sites: vec![Site {
                id: SiteId::from_u128(2),
                name: "Example Site".to_owned(),
            }],
            status: connlib_model::ResourceStatus::Offline,
        })
    }
}
