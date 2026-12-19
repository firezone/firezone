//! The GUI Client for Windows and Linux
//!
//! Most of this Client is stubbed out with panics on macOS.
//! The real macOS Client is in `swift/apple`

use crate::{
    controller::{Controller, ControllerRequest, Failure, GuiIntegration},
    deep_link,
    launch_lock::{self, FirstInstance, LaunchLock},
    logging::FileCount,
    settings::{
        self, AdvancedSettings, DeveloperSettings, DeveloperSettingsViewModel, GeneralSettings,
        GeneralSettingsViewModel, LogFilterViewModel, MdmSettings, SignInSettings,
    },
    ui::{self, Page, Ui, ViewModel},
    view::{SessionViewModel, X509Certificate},
};
use anyhow::{Context, Result, bail};
use client_ipc::{self as ipc, ClientRead, ClientWrite, SocketId};
use freya::{
    prelude::*,
    winit::{dpi::PhysicalPosition, event_loop::EventLoop, window::WindowId},
};
use futures::SinkExt as _;
use gui_ipc_msg::{ClientMsg, ServerError, ServerMsg};
use std::time::Duration;
use tokio::{runtime::Runtime, sync::mpsc};
use tokio_stream::StreamExt;
use tracing::instrument;

// macOS has no tray, only enough of the app to develop the UI.
#[cfg_attr(target_os = "macos", expect(dead_code))]
pub mod system_tray;

#[cfg(target_os = "linux")]
#[path = "gui/os_linux.rs"]
mod os;

#[cfg(target_os = "macos")]
#[path = "gui/os_macos.rs"]
mod os;

#[cfg(target_os = "windows")]
#[path = "gui/os_windows.rs"]
mod os;

pub use os::set_autostart;

const WINDOW_ICON: &[u8] = include_bytes!("../icons/128x128.png");

pub(crate) struct FreyaIntegration {
    tray: system_tray::Tray,
    /// Declared after `tray`, so the tray is removed before the event loop exits.
    gui: Gui,
}

/// The GUI thread, which runs Freya's event loop.
#[derive(Clone)]
struct Gui(LaunchHandle);

impl Gui {
    /// Runs `f` on the GUI thread.
    ///
    /// Requires `Send` because the closure crosses threads, which `LaunchHandle` does not check.
    fn post(&self, f: impl FnOnce(&mut RendererContext) + Send + 'static) {
        drop(self.0.post_callback(f));
    }

    fn update(&self, f: impl FnOnce(&mut ViewModel) + Send + 'static) {
        self.post(|ctx| {
            let mut ui = ctx.global_contexts.get_context::<Ui>();
            f(&mut ui.view_model.write());
        });
    }

    fn show(&self, page: Option<Page>) {
        self.post(move |ctx| {
            let mut ui = ctx.global_contexts.get_context::<Ui>();
            if let Some(page) = page {
                ui.page.set(page);
            }

            if let Some(window) = ctx.windows().values().next() {
                let window = window.window();
                window.set_visible(true);
                window.focus_window();
                return;
            }

            if let Err(e) = ctx.launch_window(window_config()) {
                tracing::error!("Failed to open window: {e}");
            }
        });
    }

    fn close(&self) {
        self.post(|ctx| {
            let ids = ctx.windows().keys().copied().collect::<Vec<WindowId>>();
            for id in ids {
                Platform::get().close_window(id);
            }
        });
    }
}

impl Drop for Gui {
    fn drop(&mut self) {
        tracing::debug!("Instructing the GUI to exit");

        self.post(|ctx| ctx.exit());
    }
}

fn window_config() -> WindowConfig {
    WindowConfig::new(ui::app)
        .with_size(ui::WINDOW_SIZE.0, ui::WINDOW_SIZE.1)
        .with_title("Firezone")
        .with_app_id("firezone-client-gui")
        .with_icon_bytes(WINDOW_ICON)
        .with_decorations(false)
        .with_transparency(true)
        .with_background(Color::TRANSPARENT)
        .with_resizable(false)
        .with_window_attributes(|attributes, event_loop| {
            let Some(monitor) = event_loop
                .primary_monitor()
                .or_else(|| event_loop.available_monitors().next())
            else {
                return attributes;
            };
            let (Some(origin), Some(mode)) = (monitor.position(), monitor.current_video_mode())
            else {
                return attributes;
            };
            let scale = monitor.scale_factor();
            let centre = |origin: i32, screen: u32, window: f64| {
                origin + (f64::from(screen) - window * scale) as i32 / 2
            };

            attributes.with_position(PhysicalPosition::new(
                centre(origin.x, mode.size().width, ui::WINDOW_SIZE.0),
                centre(origin.y, mode.size().height, ui::WINDOW_SIZE.1),
            ))
        })
}

impl GuiIntegration for FreyaIntegration {
    fn notify_session_changed(&self, session: &SessionViewModel) -> Result<()> {
        let session = session.clone();
        self.gui
            .update(|view_model| view_model.session = Some(session));

        Ok(())
    }

    fn notify_settings_changed(
        &self,
        mdm_settings: MdmSettings,
        general_settings: GeneralSettings,
        advanced_settings: AdvancedSettings,
        signed_in_with: Option<SignInSettings>,
    ) -> Result<()> {
        let general_settings = GeneralSettingsViewModel::new(
            mdm_settings.clone(),
            general_settings,
            advanced_settings.clone(),
            signed_in_with,
        );
        let log_filter = LogFilterViewModel::new(mdm_settings, advanced_settings);
        self.gui.update(|view_model| {
            view_model.general_settings = Some(general_settings);
            view_model.log_filter = Some(log_filter);
        });

        Ok(())
    }

    fn notify_developer_settings_changed(
        &self,
        settings: DeveloperSettingsViewModel,
    ) -> Result<()> {
        self.gui
            .update(move |view_model| view_model.developer_settings = Some(settings));

        Ok(())
    }

    fn notify_logs_recounted(&self, file_count: &FileCount) -> Result<()> {
        let file_count = file_count.clone();
        self.gui
            .update(|view_model| view_model.log_count = Some(file_count));

        Ok(())
    }

    fn notify_device_trust_changed(
        &self,
        certificate: Option<&x509_keystore::ParsedCertificate>,
    ) -> Result<()> {
        let certificate = certificate.map(X509Certificate::from);
        self.gui
            .update(|view_model| view_model.certificate = certificate);

        Ok(())
    }

    fn open_url<P: AsRef<str>>(&self, url: P) -> Result<()> {
        open::that_detached(url.as_ref())
            .with_context(|| format!("Failed to open `{}`", url.as_ref()))?;

        Ok(())
    }

    fn set_tray_icon(&mut self, icon: system_tray::Icon) {
        self.tray.set_icon(icon);
    }

    fn set_tray_menu(&mut self, app_state: system_tray::AppState) {
        self.tray.update(app_state)
    }

    fn open_tray_menu(&self) -> Result<()> {
        self.tray.open_menu()
    }

    fn close_tray_menu(&self) -> Result<()> {
        self.tray.close_menu()
    }

    fn show_notification(&self, title: impl Into<String>, body: impl Into<String>) -> Result<()> {
        spawn_notification(title.into(), body.into());

        Ok(())
    }

    fn set_window_visible(&self, visible: bool) -> Result<()> {
        if visible {
            self.gui.show(None);
        } else {
            self.gui.close();
        }

        Ok(())
    }

    fn show_overview_page(&self, session: &SessionViewModel) -> Result<()> {
        self.notify_session_changed(session)?;
        self.gui.show(Some(Page::Overview));

        Ok(())
    }

    fn show_settings_page(
        &self,
        mdm_settings: MdmSettings,
        general_settings: GeneralSettings,
        advanced_settings: AdvancedSettings,
        signed_in_with: Option<SignInSettings>,
    ) -> Result<()> {
        self.notify_settings_changed(
            mdm_settings,
            general_settings,
            advanced_settings,
            signed_in_with,
        )?;
        self.gui.show(Some(Page::Settings));

        Ok(())
    }

    fn show_about_page(&self) -> Result<()> {
        self.gui.show(Some(Page::About));

        Ok(())
    }

    async fn save_general_settings(&self, settings: &GeneralSettings) -> Result<()> {
        settings::save_general(settings).await?;

        Ok(())
    }

    async fn save_developer_settings(&self, settings: DeveloperSettings) -> Result<()> {
        settings::save_developer(settings).await?;

        Ok(())
    }
}

pub struct RunConfig {
    pub inject_faults: bool,
    pub smoke_test: bool,
    pub no_deep_links: bool,
    pub telemetry_allowed: bool,
    pub quit_after: Option<u64>,
    pub fail_with: Option<Failure>,
}

/// Shows a notification without blocking the caller.
///
/// Notifications are fire-and-forget: failures are only logged because
/// there is nothing the caller could do about them.
fn spawn_notification(title: String, body: String) {
    let app_id = os::notification_app_id();

    tokio::spawn(async move {
        match desktop_notifications::show(&app_id, &title, &body, None).await {
            Ok(()) => tracing::debug!(%title, %body, "Showed notification"),
            Err(e) => tracing::debug!(%title, "Failed to show notification: {e:#}"),
        }
    });
}

/// Deletes the file where previous versions persisted the last version we notified about.
// TODO: Remove this after a few releases.
async fn delete_legacy_version_file() {
    let Some(path) = known_dirs::session().map(|dir| dir.join("latest_version_seen.txt")) else {
        return;
    };

    match tokio::fs::remove_file(&path).await {
        Ok(()) => tracing::debug!(path = %path.display(), "Deleted legacy version file"),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => tracing::debug!("Failed to delete legacy version file: {e}"),
    }
}

/// Runs the GUI and returns on exit or unrecoverable error
#[instrument(skip_all)]
pub fn run(rt: &Runtime, config: RunConfig, reloader: logging::FilterReloadHandle) -> Result<()> {
    #[cfg(not(debug_assertions))]
    crate::package_identity::ensure_package_identity()?;

    let (gui_ipc, _launch_lock) = match rt.block_on(establish_single_instance())? {
        SingleInstance::First { server, lock } => (server, lock),
        SingleInstance::SecondHandedOff => bail!(AlreadyRunning),
    };

    let general_settings = settings::load_general_settings().unwrap_or_default();
    let developer_settings = settings::load_developer_settings().unwrap_or_default();

    let (ctlr_tx, ctlr_rx) = mpsc::channel(5);
    let tray_tx = ctlr_tx.clone();
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel::<LaunchHandle>();

    let ui = Ui::new(
        ui::Requests {
            tx: ctlr_tx.clone(),
            rt: rt.handle().clone(),
            inject_faults: config.inject_faults,
        },
        ui::Build {
            version: env!("CARGO_PKG_VERSION"),
            git_sha: git_sha::git_sha().unwrap_or("0000000000000000000000000000000000000000"),
        },
    );

    rt.spawn(delete_legacy_version_file());

    if config.smoke_test {
        let ctlr_tx = ctlr_tx.clone();
        rt.spawn(async move {
            if let Err(error) = smoke_test(ctlr_tx).await {
                tracing::error!(
                    "Error during smoke test, crashing on purpose so a dev can see our stacktraces: {error:#}"
                );
                unsafe { sadness_generator::raise_segfault() }
            }
        });
    }

    tracing::debug!(config.no_deep_links);
    if !config.no_deep_links {
        // The single-instance check is done, so register our exe
        // to handle deep links
        let exe = std::env::current_exe().context("Can't find our own exe path")?;
        deep_link::register(exe).context("Failed to register deep link handler")?;
    }

    if let Some(failure) = config.fail_with {
        let ctlr_tx = ctlr_tx.clone();
        rt.spawn(async move {
            let delay = 5;
            tracing::warn!(
                "Will crash / error / panic on purpose in {delay} seconds to test error handling."
            );
            tokio::time::sleep(Duration::from_secs(delay)).await;
            tracing::warn!("Crashing / erroring / panicking on purpose");
            ctlr_tx.send(ControllerRequest::Fail(failure)).await?;
            Ok::<_, anyhow::Error>(())
        });
    }

    if let Some(delay) = config.quit_after {
        rt.spawn(async move {
            tracing::warn!("Will quit gracefully in {delay} seconds.");
            tokio::time::sleep(Duration::from_secs(delay)).await;
            tracing::warn!("Quitting gracefully due to `--quit-after`");
            ctlr_tx
                .send(ControllerRequest::SystemTrayMenu(system_tray::Event::Quit))
                .await?;
            Ok::<_, anyhow::Error>(())
        });
    }

    let legacy_advanced_settings_path = known_dirs::settings()
        .context("`known_dirs::settings` failed")?
        .join("advanced_settings.json");

    // The tray and the controller need a handle to the running event loop.
    let ctrl_task = rt.spawn(async move {
        // Dropping it on any error below exits the event loop.
        let gui = Gui(ready_rx
            .await
            .context("Never received ready event from the GUI")?);

        let tray = {
            let gui = gui.clone();
            system_tray::Tray::new(Box::new(move |f| gui.post(move |_| f())), move |event| {
                handle_system_tray_event(&tray_tx, event);
            })
            .await?
        };

        Controller::start(
            SocketId::Tunnel,
            FreyaIntegration { tray, gui },
            ctlr_rx,
            general_settings,
            developer_settings,
            legacy_advanced_settings_path,
            reloader,
            config.telemetry_allowed,
            gui_ipc,
        )
        .await
    });

    // Building the event loop ourselves turns a missing display into an error rather than a panic.
    let event_loop = EventLoop::builder()
        .build()
        .context("Failed to start the GUI event loop")?;
    let launch_config = ui::FONTS
        .iter()
        .fold(LaunchConfig::new(), |launch_config, (family, bytes)| {
            launch_config.with_font(*family, Bytes::from_static(bytes))
        })
        .with_default_font(ui::SANS)
        .with_global_context(ui)
        .with_event_loop(event_loop)
        .with_exit_on_close(false)
        .with_task(move |proxy| async move {
            let _ = ready_tx.send(proxy);
        });

    match try_launch(launch_config) {
        Ok(()) => {}
        Err(LaunchError::Panic(payload)) => {
            let msg = payload
                .downcast_ref::<&str>()
                .copied()
                .or_else(|| payload.downcast_ref::<String>().map(String::as_str))
                .unwrap_or("unknown panic payload");

            return Err(anyhow::anyhow!("GUI panicked: {msg}").context("Failed to run GUI"));
        }
        // `LaunchError` is not `Send + Sync`, so it cannot be wrapped by `anyhow` directly.
        Err(e) => return Err(anyhow::anyhow!("{e}").context("Failed to run GUI")),
    }

    // Wait until the controller task finishes.
    rt.block_on(async move {
        tokio::time::timeout(Duration::from_secs(5), ctrl_task)
            .await
            .context("Controller failed to exit within 5s after OS-eventloop finished")?
            .context("Controller panicked")?
            .context("Controller failed")?;

        anyhow::Ok(())
    })?;

    tracing::info!("Controller exited gracefully");

    Ok(())
}

#[cfg(not(debug_assertions))]
async fn smoke_test(_: mpsc::Sender<ControllerRequest>) -> Result<()> {
    bail!("Smoke test is not built for release binaries.");
}

/// Runs a smoke test and then asks Controller to exit gracefully
///
/// You can purposely fail this test by deleting the exported zip file during
/// the 10-second sleep.
#[cfg(debug_assertions)]
async fn smoke_test(ctrl_tx: mpsc::Sender<ControllerRequest>) -> Result<()> {
    let delay = 10;
    tracing::info!("Will quit on purpose in {delay} seconds as part of the smoke test.");
    let quit_time = tokio::time::Instant::now() + Duration::from_secs(delay);

    // Test log exporting
    let path = std::path::PathBuf::from("smoke_test_log_export.zip");

    let stem = "connlib-smoke-test".into();
    match tokio::fs::remove_file(&path).await {
        Ok(()) => {}
        Err(error) => {
            if error.kind() != std::io::ErrorKind::NotFound {
                bail!("Error while removing old zip file")
            }
        }
    }
    let (done, exported) = tokio::sync::oneshot::channel();
    ctrl_tx
        .send(ControllerRequest::ExportLogs {
            path: path.clone(),
            stem,
            done,
        })
        .await
        .context("Failed to send `ExportLogs` request")?;
    exported
        .await
        .context("The Controller dropped the `ExportLogs` request")?;
    let (tx, rx) = tokio::sync::oneshot::channel();
    ctrl_tx
        .send(ControllerRequest::ClearLogs(tx))
        .await
        .context("Failed to send `ClearLogs` request")?;
    rx.await
        .context("Failed to await `ClearLogs` result")?
        .map_err(|s| anyhow::anyhow!(s))
        .context("`ClearLogs` failed")?;

    // Round-trip a settings save through the Tunnel service so we exercise
    // the protected-storage IPC path. The reply lands in the controller's
    // `AdvancedSettingsApplied` arm; we just need to give it time to land.
    ctrl_tx
        .send(ControllerRequest::ApplyLogFilter(
            AdvancedSettings::default().log_filter,
        ))
        .await
        .context("Failed to send `ApplyLogFilter` request")?;

    // Give the app some time to export the zip and reach steady state
    tokio::time::sleep_until(quit_time).await;

    // Check results of tests
    let zip_len = tokio::fs::metadata(&path)
        .await
        .context("Failed to get zip file metadata")?
        .len();
    if zip_len <= 22 {
        bail!("Exported log zip just has the file header");
    }
    tokio::fs::remove_file(&path)
        .await
        .context("Failed to remove zip file")?;
    tracing::info!(?path, ?zip_len, "Exported log zip looks okay");

    // Check that the protected settings file was written by the Tunnel service.
    anyhow::ensure!(tokio::fs::try_exists(crate::settings::advanced_settings_path()?).await?);

    tracing::info!("Quitting on purpose because of `smoke-test` subcommand");
    ctrl_tx
        .send(ControllerRequest::SystemTrayMenu(system_tray::Event::Quit))
        .await
        .context("Failed to send Quit request")?;

    Ok::<_, anyhow::Error>(())
}

fn handle_system_tray_event(req_tx: &mpsc::Sender<ControllerRequest>, event: system_tray::Event) {
    // `try_send`, because this runs on the GUI or the tray's thread. Tray clicks are
    // human-paced, so the bounded channel won't realistically fill.
    if let Err(e) = req_tx.try_send(ControllerRequest::SystemTrayMenu(event)) {
        tracing::error!("Failed to send tray event: {e}");
    }
}

/// Whether Windows Installer is running, e.g. while it updates Firezone.
pub fn is_installer_running() -> bool {
    os::is_installer_running()
}

/// Tells the user that Firezone is being updated.
///
/// Resolves once Windows has the toast, so we can exit right after.
pub async fn notify_updating() {
    match desktop_notifications::show(
        &os::notification_app_id(),
        "Updating Firezone",
        "Firezone is being updated. Start it again in a minute.",
        None,
    )
    .await
    {
        Ok(()) => tracing::debug!("Showed update notification"),
        Err(e) => tracing::warn!("Failed to show update notification: {e:#}"),
    }
}

#[derive(Debug, thiserror::Error)]
#[error("Another instance of Firezone is already running")]
pub struct AlreadyRunning;

#[derive(Debug, thiserror::Error)]
#[error("Failed to communicate with existing Firezone instance")]
pub struct NewInstanceHandshakeFailed(anyhow::Error);

/// Outcome of [`establish_single_instance`].
pub enum SingleInstance {
    /// We acquired the launch lock and now own the GUI IPC pipe
    /// server. The caller proceeds with normal startup; the
    /// `LaunchLock` must outlive the IPC server.
    First {
        server: ipc::Server,
        lock: LaunchLock,
    },
    /// Another instance was already running. We connected to its GUI
    /// IPC pipe, sent `ClientMsg::NewInstance`, awaited the `Ack`,
    /// and closed our end. Production callers bail with
    /// [`AlreadyRunning`] here; the `single-instance` subcommand uses
    /// it as a successful end state for the second-instance side of
    /// the smoke test.
    SecondHandedOff,
}

/// Acquire the launch lock and produce a [`SingleInstance`] describing
/// which role this process plays.
/// First instance: opens the GUI IPC pipe server. Second instance:
/// connects to the running instance, drives the `NewInstance` -> `Ack`
/// handshake to completion, and reports `SecondHandedOff`.
pub async fn establish_single_instance() -> Result<SingleInstance> {
    match launch_lock::acquire()? {
        FirstInstance::Yes(lock) => {
            tracing::debug!("Acquired launch lock, we are the first GUI instance");

            let server =
                ipc::Server::new(SocketId::Gui).context("Failed to create GUI IPC socket")?;
            Ok(SingleInstance::First { server, lock })
        }
        FirstInstance::No => {
            tracing::debug!("Encountered existing launch lock, we are not the first GUI instance");

            // Hand off to the running instance.
            let (read, write) = ipc::connect::<Result<ServerMsg, ServerError>, ClientMsg>(
                SocketId::Gui,
                ipc::ConnectOptions { num_attempts: 3 },
            )
            .await
            .context("Failed to connect to running Firezone instance")
            .map_err(NewInstanceHandshakeFailed)?;

            tokio::time::timeout(Duration::from_secs(5), new_instance_handshake(read, write))
                .await
                .context("Failed to handshake with existing instance in 5s")
                .map_err(NewInstanceHandshakeFailed)?
                .map_err(NewInstanceHandshakeFailed)?;

            Ok(SingleInstance::SecondHandedOff)
        }
    }
}

/// Accept exactly one client on `server`, read its first
/// [`ClientMsg`], send a `ServerMsg::Ack`, and return the message
/// so the caller can log / assert on it.
///
/// Used by the `single-instance` subcommand to exercise the
/// pipe-server side of the launch-lock hand-off without standing up
/// the controller or any other normal-runtime machinery. Production
/// code uses the same `ipc::Server` + framed reader/writer types
/// through `Controller`, but iterating over many clients in an
/// accept loop, not one-shot.
pub async fn accept_one_for_debug(server: &mut ipc::Server) -> Result<ClientMsg> {
    let (mut read, mut write, _pid) = server
        .next_client_split::<ClientMsg, Result<ServerMsg, ServerError>>()
        .await
        .context("Failed to accept GUI IPC client")?;
    let msg = read
        .next()
        .await
        .context("No frame received from second instance")?
        .context("Failed to read frame from second instance")?;
    write
        .send(&Ok(ServerMsg::Ack))
        .await
        .context("Failed to ack second instance")?;
    Ok(msg)
}

async fn new_instance_handshake(
    mut read: ClientRead<Result<ServerMsg, ServerError>>,
    mut write: ClientWrite<ClientMsg>,
) -> Result<()> {
    write.send(&ClientMsg::NewInstance).await?;
    let response = read
        .next()
        .await
        .context("No response received")?
        .context("Failed to receive response")??;

    anyhow::ensure!(response == ServerMsg::Ack);

    Ok(())
}

pub async fn send_and_await_ack(msg: ClientMsg) -> Result<()> {
    let response = ipc::request::<_, Result<ServerMsg, ServerError>>(SocketId::Gui, msg).await??;

    anyhow::ensure!(response == ServerMsg::Ack);

    tracing::info!("Running instance acknowledged the request, goodbye!");

    Ok(())
}
