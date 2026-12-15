use crate::{
    settings::{load_advanced_settings, load_mdm_settings},
    updates,
};
use anyhow::{Context as _, Result};
use bin_shared::{DnsControlMethod, signals};
use futures::channel::mpsc;
use semver::Version;
use std::path::PathBuf;
use std::{
    ffi::{OsStr, OsString, c_void},
    mem::size_of,
    os::windows::process::CommandExt as _,
    sync::LazyLock,
    time::Duration,
};
use windows::{
    Win32::{
        Foundation::{HANDLE, HLOCAL, WIN32_ERROR},
        Security::{
            Authorization::ConvertSidToStringSidW, GetTokenInformation, LookupAccountSidW,
            SID_NAME_USE, TOKEN_ELEVATION, TOKEN_QUERY, TOKEN_USER, TokenElevation, TokenUser,
        },
        System::{
            ApplicationInstallationAndServicing::{
                MSIDBOPEN_READONLY, MSIHANDLE, MsiDatabaseOpenViewW, MsiOpenDatabaseW,
                MsiRecordGetStringW, MsiViewExecute, MsiViewFetch,
            },
            Threading::{
                DETACHED_PROCESS, GetCurrentProcess, OpenProcess, OpenProcessToken,
                PROCESS_QUERY_LIMITED_INFORMATION,
            },
        },
    },
    core::{HSTRING, Owned, PWSTR},
};
use windows_service::{
    service::{
        ServiceAccess, ServiceControl, ServiceControlAccept, ServiceErrorControl, ServiceExitCode,
        ServiceInfo, ServiceStartType, ServiceState, ServiceStatus, ServiceType,
    },
    service_control_handler::{self, ServiceControlHandlerResult},
    service_manager::{ServiceManager, ServiceManagerAccess},
};

use client_ipc::SocketId;

const SERVICE_NAME: &str = "firezone_client_ipc";
const SERVICE_TYPE: ServiceType = ServiceType::OWN_PROCESS;

/// Returns true if the Tunnel service can run properly
pub fn elevation_check() -> Result<bool> {
    let token = ProcessToken::our_process().context("Failed to get process token")?;
    let elevated = token
        .is_elevated()
        .context("Failed to get elevation status")?;
    let username = token.username().context("Failed to get username")?;

    tracing::debug!(%username, %elevated);

    Ok(elevated)
}

// https://stackoverflow.com/questions/8046097/how-to-check-if-a-process-has-the-administrative-rights/8196291#8196291
pub(crate) struct ProcessToken {
    inner: Owned<HANDLE>,
}

impl ProcessToken {
    fn our_process() -> Result<Self> {
        // SAFETY: Calling C APIs is unsafe
        // `GetCurrentProcess` returns a pseudo-handle which does not need to be closed.
        // Docs say nothing about thread safety. <https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-getcurrentprocess>
        let our_proc = unsafe { GetCurrentProcess() };
        let mut inner = HANDLE::default();
        // SAFETY: We just created `inner`, and moving a `HANDLE` is safe.
        // Docs say nothing about threads or safety: <https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-openprocesstoken>
        unsafe { OpenProcessToken(our_proc, TOKEN_QUERY, &mut inner) }
            .context("`OpenProcessToken` failed")?;
        // SAFETY: `OpenProcessToken` succeeded, so `inner` is a real token
        // handle that we now own and must release with `CloseHandle`.
        Ok(Self {
            inner: unsafe { Owned::new(inner) },
        })
    }

    fn is_elevated(&self) -> Result<bool> {
        let mut elevation = TOKEN_ELEVATION::default();
        let token_elevation_sz = u32::try_from(size_of::<TOKEN_ELEVATION>())
            .context("Failed to convert `TOKEN_ELEVATION` to u32")?;
        let mut return_size = 0u32;
        // SAFETY: Docs say nothing about threads or safety <https://learn.microsoft.com/en-us/windows/win32/api/securitybaseapi/nf-securitybaseapi-gettokeninformation>
        // The type of `elevation` varies based on the 2nd parameter, but we hard-coded that.
        // It should be fine.
        unsafe {
            GetTokenInformation(
                *self.inner,
                TokenElevation,
                Some(&mut elevation as *mut _ as *mut c_void),
                token_elevation_sz,
                &mut return_size as *mut _,
            )
        }?;
        Ok(elevation.TokenIsElevated == 1)
    }

    fn username(&self) -> Result<String> {
        // Normally, the pattern here is to call `GetTokenInformation` with a size of 0 and retrieve the necessary buffer length from the first error.
        // This doesn't seem to work in this case so we just allocate a hopefully sufficiently large buffer ahead of time.
        let token_user_sz = 1024;
        let mut token_user = vec![0u8; token_user_sz as usize];
        let token_user = token_user.as_mut_ptr() as *mut TOKEN_USER;

        let mut return_sz = 0;

        // Fetch the actual user information.
        // SAFETY: Docs say nothing about threads or safety <https://learn.microsoft.com/en-us/windows/win32/api/securitybaseapi/nf-securitybaseapi-gettokeninformation>
        unsafe {
            GetTokenInformation(
                *self.inner,
                TokenUser,
                Some(token_user as *mut c_void),
                token_user_sz,
                &mut return_sz,
            )
        }?;

        let mut name = vec![0u16; 256];
        let mut domain = vec![0u16; 256];
        let mut name_size = name.len() as u32;
        let mut domain_size = domain.len() as u32;
        let mut sid_type = SID_NAME_USE::default();

        // Convert account ID to human-friendly name.

        // SAFETY: We allocated the buffer.
        let sid = unsafe { (*token_user).User.Sid };

        // SAFETY: Docs say nothing about threads or safety <https://learn.microsoft.com/en-us/windows/win32/api/securitybaseapi/nf-securitybaseapi-gettokeninformation>
        unsafe {
            LookupAccountSidW(
                None,
                sid,
                Some(PWSTR::from_raw(name.as_mut_ptr())),
                &mut name_size,
                Some(PWSTR::from_raw(domain.as_mut_ptr())),
                &mut domain_size,
                &mut sid_type,
            )
        }?;

        let name = String::from_utf16_lossy(&name[..name_size as usize]);
        let domain = String::from_utf16_lossy(&domain[..domain_size as usize]);

        Ok(format!("{name}\\{domain}"))
    }

    /// Opens the access token of another process by PID.
    pub(crate) fn from_pid(pid: u32) -> Result<Self> {
        // SAFETY: `OpenProcess` returns a real handle that must be closed; we
        // hand it to `Owned<HANDLE>` so it gets released at scope exit even if
        // `OpenProcessToken` below fails.
        let process = unsafe {
            Owned::new(
                OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
                    .context("`OpenProcess` failed")?,
            )
        };
        let mut inner = HANDLE::default();
        // SAFETY: `*process` is a valid handle and `inner` is a fresh out-param.
        unsafe { OpenProcessToken(*process, TOKEN_QUERY, &mut inner) }
            .context("`OpenProcessToken` failed")?;
        // SAFETY: `OpenProcessToken` succeeded, so `inner` is a real token
        // handle that we now own and must release with `CloseHandle`.
        Ok(Self {
            inner: unsafe { Owned::new(inner) },
        })
    }

    /// Returns the token user's SID in string form (e.g. `S-1-5-21-...`).
    pub(crate) fn user_sid_string(&self) -> Result<String> {
        // As in `username`, over-allocate rather than sizing with a first call.
        let token_user_sz = 1024u32;
        let mut token_user = vec![0u8; token_user_sz as usize];
        let token_user = token_user.as_mut_ptr() as *mut TOKEN_USER;
        let mut return_sz = 0;

        // SAFETY: the buffer is large enough to hold a `TOKEN_USER`.
        unsafe {
            GetTokenInformation(
                *self.inner,
                TokenUser,
                Some(token_user as *mut c_void),
                token_user_sz,
                &mut return_sz,
            )
        }?;

        // SAFETY: `GetTokenInformation` populated the `TOKEN_USER`.
        let sid = unsafe { (*token_user).User.Sid };

        let mut sid_str = PWSTR::null();
        // SAFETY: `sid` is valid; `ConvertSidToStringSidW` allocates `sid_str`
        // via `LocalAlloc`. We wrap it in `Owned<HLOCAL>` so `LocalFree` runs
        // on scope exit even if `to_string` fails.
        unsafe { ConvertSidToStringSidW(sid, &mut sid_str) }
            .context("`ConvertSidToStringSidW` failed")?;
        // SAFETY: `sid_str` came from `ConvertSidToStringSidW` which allocates
        // via `LocalAlloc`, so `LocalFree` is the matching release.
        let _sid_str_owned = unsafe { Owned::new(HLOCAL(sid_str.0 as *mut c_void)) };

        // SAFETY: on success `sid_str` points at a NUL-terminated UTF-16 string.
        unsafe { sid_str.to_string() }.context("SID string was not valid UTF-16")
    }
}

pub fn install() -> Result<()> {
    let manager_access = ServiceManagerAccess::CONNECT | ServiceManagerAccess::CREATE_SERVICE;
    let service_manager = ServiceManager::local_computer(None::<&str>, manager_access)?;

    let name = "FirezoneClientTunnelServiceDebug";

    // Un-install existing one first if needed
    if let Err(e) = uninstall_tunnel_service(&service_manager, name)
        .with_context(|| format!("Failed to uninstall `{name}`"))
    {
        tracing::debug!("{e:#}");
    }

    let executable_path = std::env::current_exe()?;
    let service_info = ServiceInfo {
        name: OsString::from(name),
        display_name: OsString::from("Firezone Tunnel Service (Debug)"),
        service_type: ServiceType::OWN_PROCESS,
        start_type: ServiceStartType::AutoStart,
        error_control: ServiceErrorControl::Normal,
        executable_path,
        launch_arguments: vec!["run".into()],
        dependencies: vec![],
        account_name: None,
        account_password: None,
    };
    let service = service_manager.create_service(&service_info, ServiceAccess::CHANGE_CONFIG)?;
    service.set_description("Description")?;
    Ok(())
}

fn uninstall_tunnel_service(
    service_manager: &ServiceManager,
    name: impl AsRef<OsStr>,
) -> Result<()> {
    let service_access = ServiceAccess::DELETE;
    let service = service_manager.open_service(name, service_access)?;
    service.delete()?;

    Ok(())
}

/// Cross-platform entry point for systemd / Windows services
///
/// Linux uses the CLI args from here, Windows does not
pub fn run(_log_dir: Option<PathBuf>, _dns_control: DnsControlMethod) -> Result<()> {
    windows_service::service_dispatcher::start(SERVICE_NAME, run_service_ffi).context("windows_service::service_dispatcher failed. This isn't running in an interactive terminal, right?")
}

static DEBUG_UPDATE_CHECK: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// Pretends to be version 1.0.0, checks for updates right away and then every 30 seconds,
/// and installs a downloaded update at startup regardless of uptime.
pub fn enable_debug_update_check() {
    DEBUG_UPDATE_CHECK.store(true, std::sync::atomic::Ordering::Relaxed);
}

// Generates `run_service_ffi` from `service_run`
windows_service::define_windows_service!(run_service_ffi, run_service);

fn run_service(arguments: Vec<OsString>) {
    // `arguments` doesn't seem to work right when running as a Windows service
    // (even though it's meant for that) so just use the default log dir.
    let (_handle, log_filter_reloader, _flow_log_guard, _cleanup) =
        crate::logging::setup_tunnel(None).expect("Should be able to set up logging");

    tracing::info!(?arguments, "run_service");

    if !elevation_check().is_ok_and(|elevated| elevated) {
        tracing::info!("Tunnel service failed its elevation check, try running as admin / root");

        return;
    }

    let rt = match async_runtime::current_thread() {
        Ok(rt) => rt,
        Err(e) => {
            tracing::error!("{e:#}");

            return;
        }
    };

    let (mut shutdown_tx, shutdown_rx) = mpsc::channel(1);

    let event_handler = move |control_event| -> ServiceControlHandlerResult {
        tracing::debug!(?control_event);
        match control_event {
            // TODO
            ServiceControl::Interrogate => ServiceControlHandlerResult::NoError,
            ServiceControl::PowerEvent(event) => {
                tracing::info!(?event, "Power event");
                ServiceControlHandlerResult::NoError
            }
            ServiceControl::Shutdown | ServiceControl::Stop => {
                if shutdown_tx.try_send(()).is_err() {
                    tracing::error!("Should be able to send shutdown signal");
                }
                ServiceControlHandlerResult::NoError
            }
            ServiceControl::UserEvent(_) => ServiceControlHandlerResult::NoError,
            ServiceControl::Continue
            | ServiceControl::NetBindAdd
            | ServiceControl::NetBindDisable
            | ServiceControl::NetBindEnable
            | ServiceControl::NetBindRemove
            | ServiceControl::ParamChange
            | ServiceControl::Pause
            | ServiceControl::Preshutdown
            | ServiceControl::HardwareProfileChange(_)
            | ServiceControl::SessionChange(_)
            | ServiceControl::TimeChange
            | ServiceControl::TriggerEvent => {
                tracing::warn!(?control_event, "Unhandled service control event");
                ServiceControlHandlerResult::NotImplemented
            }
            _ => ServiceControlHandlerResult::NotImplemented,
        }
    };

    let status_handle = match service_control_handler::register(SERVICE_NAME, event_handler)
        .context("Failed to register Windows service")
    {
        Ok(handle) => handle,
        Err(e) => {
            tracing::error!("{e:#}");
            return;
        }
    };

    // Tell Windows that we're running (equivalent to sd_notify in systemd)
    let _ = status_handle.set_service_status(ServiceStatus {
        service_type: SERVICE_TYPE,
        current_state: ServiceState::Running,
        controls_accepted: ServiceControlAccept::POWER_EVENT
            | ServiceControlAccept::SHUTDOWN
            | ServiceControlAccept::STOP,
        exit_code: ServiceExitCode::Win32(0),
        checkpoint: 0,
        wait_hint: Duration::default(),
        process_id: None,
    });

    let mut signals = signals::Terminate::from_channel(shutdown_rx);

    let result = rt
        .block_on(super::ipc_listen(
            DnsControlMethod::Nrpt,
            &log_filter_reloader,
            SocketId::Tunnel,
            &mut signals,
        ))
        .inspect_err(|e| tracing::error!("Tunnel service failed: {e:#}"));

    // Tell Windows that we're stopping
    // Per Windows docs, this will cause Windows to kill our process eventually.
    let _ = status_handle.set_service_status(ServiceStatus {
        service_type: SERVICE_TYPE,
        current_state: ServiceState::Stopped,
        controls_accepted: ServiceControlAccept::empty(),
        exit_code: ServiceExitCode::Win32(if result.is_ok() { 0 } else { 1 }),
        checkpoint: 0,
        wait_hint: Duration::default(),
        process_id: None,
    });

    rt.shutdown_timeout(Duration::from_secs(1)); // Ensure we don't block forever on a task in the blocking pool.
}

/// Starts installing a downloaded update if Windows just booted.
///
/// `msiexec` stops this service during the upgrade.
pub(crate) async fn start_downloaded_update() -> Option<std::process::Child> {
    LazyLock::force(&DOWNGRADED_FROM);

    let debug_update_check = DEBUG_UPDATE_CHECK.load(std::sync::atomic::Ordering::Relaxed);
    if !debug_update_check && !is_boot_install_due() {
        return None;
    }
    if !are_update_checks_allowed() {
        return None;
    }

    let result = async {
        let Some(version) = delete_stale_downloads(&our_version()?).await? else {
            return Ok(None);
        };
        if let Err(e) = verify(msi_path(&version)?, version.clone(), Revocation::Offline).await {
            delete_downloads().await?;
            return Err(e);
        }

        anyhow::Ok(Some(install_update(&version)?))
    }
    .await;

    result
        .inspect_err(|e| tracing::warn!("Failed to install update: {e:#}"))
        .ok()
        .flatten()
}

/// Downloads newer versions for [`start_downloaded_update`].
///
/// Publishes the version of the verified download in `downloaded_tx`.
pub(crate) async fn check_for_updates(
    device_id: String,
    downloaded_tx: tokio::sync::watch::Sender<Option<Version>>,
) {
    let debug_update_check = DEBUG_UPDATE_CHECK.load(std::sync::atomic::Ordering::Relaxed);
    let ours = match our_version() {
        Ok(ours) => ours,
        Err(e) => {
            tracing::error!("{e:#}");
            return;
        }
    };
    if let Some(old_dir) = known_dirs::tunnel_service_config().map(|dir| dir.join("update")) {
        match tokio::fs::remove_dir_all(&old_dir).await {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => tracing::debug!("Failed to delete `{}`: {e}", old_dir.display()),
        }
    }
    let downloaded = delete_stale_downloads(&ours)
        .await
        .inspect_err(|e| tracing::debug!("Failed to delete stale updates: {e:#}"))
        .ok()
        .flatten();

    let mut notifier = if debug_update_check {
        updates::Notifier::debug(ours)
    } else {
        updates::Notifier::daily(ours, device_id)
    };
    if let Some(version) = downloaded
        && are_update_checks_allowed()
    {
        downloaded_tx.send_replace(Some(version.clone()));
        notifier.offer(version);
    }

    loop {
        match notifier.next(are_update_checks_allowed).await {
            Some(version) => match download_update(&version).await {
                Ok(()) => {
                    downloaded_tx.send_replace(Some(version));
                }
                Err(e) => {
                    tracing::debug!(%version, "Failed to download update: {e:#}");
                    downloaded_tx.send_replace(None);
                    notifier.retry();
                }
            },
            None => {
                downloaded_tx.send_replace(None);
                if let Err(e) = delete_downloads().await {
                    tracing::debug!("{e:#}");
                }
            }
        }
    }
}

fn our_version() -> Result<Version> {
    if DEBUG_UPDATE_CHECK.load(std::sync::atomic::Ordering::Relaxed) {
        return Ok(Version::new(1, 0, 0));
    }

    updates::current_version()
}

fn are_update_checks_allowed() -> bool {
    if DOWNGRADED_FROM.is_some() {
        return false;
    }

    match load_mdm_settings() {
        Ok(mdm_settings) if mdm_settings.check_for_updates == Some(false) => {
            tracing::debug!("Update checks are disabled by policy");
            return false;
        }
        Ok(mdm_settings) if mdm_settings.check_for_updates == Some(true) => return true,
        Ok(_) => {}
        Err(e) => tracing::debug!("Failed to read MDM policy: {e:#}"),
    }

    match load_advanced_settings() {
        Ok(settings) if !settings.install_updates => {
            tracing::debug!("Automatic updates are turned off");
            false
        }
        Ok(_) => true,
        Err(e) => {
            tracing::debug!("Failed to load advanced settings: {e:#}");
            true
        }
    }
}

/// The highest version that ran on this device, if it is higher than ours.
static DOWNGRADED_FROM: LazyLock<Option<Version>> = LazyLock::new(record_highest_version);

/// Stores our version as the highest one that ran unless a higher one did, and returns that one.
fn record_highest_version() -> Option<Version> {
    let ours = updates::current_version().ok()?;
    let path = known_dirs::tunnel_service_config()?.join("highest_version.txt");
    let highest = match std::fs::read_to_string(&path) {
        Ok(highest) => Version::parse(highest.trim())
            .inspect_err(|e| tracing::debug!("Failed to parse the highest version that ran: {e}"))
            .ok(),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => {
            tracing::debug!("Failed to read the highest version that ran: {e}");
            None
        }
    };

    match highest {
        Some(highest) if highest > ours => {
            tracing::info!(
                "Firezone was downgraded from {highest} to {ours}, not installing updates automatically"
            );

            Some(highest)
        }
        Some(highest) if highest == ours => None,
        _ => {
            if let Err(e) = std::fs::write(&path, ours.to_string()) {
                tracing::debug!("Failed to save the highest version that ran: {e}");
            }

            None
        }
    }
}

/// Starts `msiexec` on a verified MSI, which stops this service during the upgrade.
fn install_update(version: &Version) -> Result<std::process::Child> {
    let msi = msi_path(version)?;
    tracing::info!(msi = %msi.display(), "Starting `msiexec`");

    let log_dir = tunnel_service_logs()?;
    crate::logging::create_tunnel_log_dir(&log_dir)?;

    std::process::Command::new("msiexec.exe")
        .arg("/i")
        .arg(msi)
        .args(["/qn", "/norestart", "/l*v+"])
        .arg(log_dir.join(format!("msiexec.{version}.log")))
        .creation_flags(DETACHED_PROCESS.0)
        .spawn()
        .context("Failed to start `msiexec`")
}

/// How long after booting Windows we install a downloaded update right away.
const BOOT_INSTALL_WINDOW: Duration = Duration::from_secs(5 * 60);

fn tunnel_service_logs() -> Result<PathBuf> {
    known_dirs::tunnel_service_logs().context("Failed to find the Tunnel service log dir")
}

/// Whether Windows booted within [`BOOT_INSTALL_WINDOW`] and `msiexec` did not run since.
///
/// `msiexec` restarts this service when it rolls back a failed upgrade.
fn is_boot_install_due() -> bool {
    // SAFETY: `GetTickCount64` has no preconditions.
    let uptime = Duration::from_millis(unsafe {
        windows::Win32::System::SystemInformation::GetTickCount64()
    });
    if uptime > BOOT_INSTALL_WINDOW {
        return false;
    }

    let Ok(entries) = tunnel_service_logs().and_then(|dir| Ok(std::fs::read_dir(dir)?)) else {
        return true;
    };
    let ran_since_boot = entries
        .flatten()
        .filter(|entry| is_msiexec_log(&entry.file_name()))
        .filter_map(|entry| entry.metadata().ok()?.modified().ok())
        .any(|modified| modified.elapsed().is_ok_and(|age| age < uptime));

    !ran_since_boot
}

/// `msiexec` appends to one log per version in the Tunnel service's log dir, which only `LocalSystem` and Administrators can write to and exporting logs includes.
fn is_msiexec_log(name: &std::ffi::OsStr) -> bool {
    name.to_str()
        .is_some_and(|name| name.starts_with("msiexec.") && name.ends_with(".log"))
}

fn update_dir() -> Result<PathBuf> {
    known_dirs::platform::tunnel_service_updates().context("Failed to find the update dir")
}

/// Creates the update dir writable only by `LocalSystem` and Administrators,
/// so an MSI in there cannot be swapped between verifying and installing it.
fn create_update_dir(dir: &std::path::Path) -> Result<()> {
    std::fs::create_dir(dir).with_context(|| format!("Failed to create `{}`", dir.display()))?;
    ensure_trusted_update_dir(dir)?;
    windows_security::SecurityDescriptor::from_sddl("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)")?
        .apply_to_path(dir)
        .context("Failed to set permissions on the update dir")?;
    // Users could add entries before the DACL above was in place.
    anyhow::ensure!(
        std::fs::read_dir(dir)?.next().is_none(),
        "`{}` is not empty",
        dir.display()
    );

    Ok(())
}

/// Fails if the update dir or `dev.firezone.client` is a link or was created by a user.
fn ensure_trusted_update_dir(dir: &std::path::Path) -> Result<()> {
    for path in dir.ancestors().take(2) {
        bin_shared::windows::ensure_trusted_owner(path)?;
    }

    Ok(())
}

fn msi_path(version: &Version) -> Result<PathBuf> {
    let path = update_dir()?.join(format!("Firezone_{version}.msi"));

    Ok(path)
}

/// Deletes downloaded MSIs that are not newer than `ours` and returns the version of the one that is.
async fn delete_stale_downloads(ours: &Version) -> Result<Option<Version>> {
    let dir = update_dir()?;
    let mut entries = match tokio::fs::read_dir(&dir).await {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e).with_context(|| format!("Failed to read `{}`", dir.display())),
    };
    ensure_trusted_update_dir(&dir)?;

    let mut newer = None;
    while let Some(entry) = entries.next_entry().await? {
        let name = entry.file_name();
        let Some(version) = name
            .to_str()
            .and_then(|name| name.strip_prefix("Firezone_")?.strip_suffix(".msi"))
        else {
            continue; // E.g. an unfinished download.
        };

        match version.parse::<Version>() {
            Ok(version) if version > *ours => newer = Some(version),
            Ok(_) | Err(_) => tokio::fs::remove_file(entry.path()).await?,
        }
    }

    Ok(newer)
}

/// Downloads the MSI of `version` unless it is already there.
///
/// Only a verified download gets the name of the MSI.
async fn download_update(version: &Version) -> Result<()> {
    let msi = msi_path(version)?;
    if matches!(tokio::fs::try_exists(&msi).await, Ok(true)) {
        tracing::debug!(%version, "Update is already downloaded");
        return Ok(());
    }

    delete_downloads().await?;
    let dir = update_dir()?;
    tokio::task::spawn_blocking(move || create_update_dir(&dir))
        .await
        .context("Failed to join task creating the update dir")??;

    let url = updates::download_url(version)?;
    let partial = msi.with_extension("msi.partial");
    download(&url, &partial)
        .await
        .with_context(|| format!("Failed to download `{url}`"))?;
    if let Err(e) = verify(partial.clone(), version.clone(), Revocation::Online).await {
        let _ = tokio::fs::remove_file(&partial).await;
        return Err(e);
    }
    tokio::fs::rename(&partial, &msi)
        .await
        .with_context(|| format!("Failed to rename `{}`", partial.display()))?;

    tracing::info!(%version, "Downloaded update");

    Ok(())
}

async fn delete_downloads() -> Result<()> {
    let dir = update_dir()?;
    match tokio::fs::remove_dir_all(&dir).await {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e).with_context(|| format!("Failed to delete `{}`", dir.display())),
    }

    Ok(())
}

/// Whether checking the signature may fetch revocation lists from the network.
#[derive(Clone, Copy)]
enum Revocation {
    Online,
    Offline,
}

async fn verify(msi: PathBuf, version: Version, revocation: Revocation) -> Result<()> {
    tokio::task::spawn_blocking(move || {
        verify_signature(&msi, revocation)
            .with_context(|| format!("Failed to verify signature of `{}`", msi.display()))?;
        verify_msi_properties(&msi, &version)
            .with_context(|| format!("Failed to verify properties of `{}`", msi.display()))?;

        anyhow::Ok(())
    })
    .await
    .context("Failed to join verification task")??;

    Ok(())
}

async fn download(url: &url::Url, path: &std::path::Path) -> Result<()> {
    use tokio::io::AsyncWriteExt as _;

    let mut response = reqwest::Client::builder()
        .timeout(Duration::from_secs(600))
        .build()?
        .get(url.as_str())
        .send()
        .await?
        .error_for_status()?;

    let mut file = tokio::fs::File::create_new(path)
        .await
        .with_context(|| format!("Failed to create `{}`", path.display()))?;
    while let Some(chunk) = response.chunk().await? {
        file.write_all(&chunk).await?;
    }
    file.sync_all().await?;

    Ok(())
}

/// Checks that the file has a valid Authenticode signature from Firezone's certificate.
fn verify_signature(path: &std::path::Path, revocation: Revocation) -> Result<()> {
    use std::os::windows::ffi::OsStrExt as _;
    use windows::{
        Win32::{
            Foundation::HWND,
            Security::{
                Cryptography::{
                    CERT_NAME_STR_REVERSE_FLAG, CERT_STRING_TYPE, CERT_X500_NAME_STR,
                    CertNameToStrW, X509_ASN_ENCODING,
                },
                WinTrust::{
                    WINTRUST_DATA, WINTRUST_DATA_0, WINTRUST_FILE_INFO,
                    WTD_CACHE_ONLY_URL_RETRIEVAL, WTD_CHOICE_FILE,
                    WTD_REVOCATION_CHECK_CHAIN_EXCLUDE_ROOT, WTD_REVOKE_NONE,
                    WTD_REVOKE_WHOLECHAIN, WTD_STATEACTION_CLOSE, WTD_STATEACTION_VERIFY,
                    WTD_UI_NONE, WTHelperGetProvCertFromChain, WTHelperGetProvSignerFromChain,
                    WTHelperProvDataFromStateData, WinVerifyTrust,
                },
            },
        },
        core::{GUID, PCWSTR},
    };

    /// `WINTRUST_ACTION_GENERIC_VERIFY_V2`, the Authenticode policy.
    const GENERIC_VERIFY_V2: GUID = GUID::from_u128(0x00aac56b_cd44_11d0_8cc2_00c04fc295ee);

    let path = path
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect::<Vec<u16>>();
    let mut file_info = WINTRUST_FILE_INFO {
        cbStruct: size_of::<WINTRUST_FILE_INFO>() as u32,
        pcwszFilePath: PCWSTR(path.as_ptr()),
        ..Default::default()
    };
    let (revocation_checks, provider_flags) = match revocation {
        Revocation::Online => (
            WTD_REVOKE_WHOLECHAIN,
            WTD_REVOCATION_CHECK_CHAIN_EXCLUDE_ROOT,
        ),
        Revocation::Offline => (WTD_REVOKE_NONE, WTD_CACHE_ONLY_URL_RETRIEVAL),
    };
    let mut data = WINTRUST_DATA {
        cbStruct: size_of::<WINTRUST_DATA>() as u32,
        dwUIChoice: WTD_UI_NONE,
        fdwRevocationChecks: revocation_checks,
        dwUnionChoice: WTD_CHOICE_FILE,
        dwStateAction: WTD_STATEACTION_VERIFY,
        dwProvFlags: provider_flags,
        Anonymous: WINTRUST_DATA_0 {
            pFile: &mut file_info,
        },
        ..Default::default()
    };
    let mut action = GENERIC_VERIFY_V2;

    // SAFETY: `action`, `data` and the `file_info` it points at outlive the call.
    // `WTD_UI_NONE` keeps the call non-interactive, so no window handle is needed.
    let status = unsafe {
        WinVerifyTrust(
            HWND::default(),
            &mut action,
            (&raw mut data).cast::<c_void>(),
        )
    };

    let signer = (status == 0).then(|| {
        // SAFETY: A successful `WTD_STATEACTION_VERIFY` leaves provider state with the
        // signer's certificate chain in `hWVTStateData`, valid until we close it below.
        // Each helper returns null if what it looks up is missing.
        unsafe {
            let provider = WTHelperProvDataFromStateData(data.hWVTStateData);
            let signer = WTHelperGetProvSignerFromChain(provider, 0, false, 0);
            let cert = signer
                .as_mut()
                .map(|signer| WTHelperGetProvCertFromChain(signer, 0))
                .and_then(|cert| cert.as_ref())
                .and_then(|cert| cert.pCert.as_ref())
                .and_then(|cert| cert.pCertInfo.as_ref());

            cert.map(|cert| {
                let format = CERT_STRING_TYPE(CERT_X500_NAME_STR.0 | CERT_NAME_STR_REVERSE_FLAG);
                let len = CertNameToStrW(X509_ASN_ENCODING, &cert.Subject, format, None);
                let mut subject = vec![0u16; len as usize];
                let len =
                    CertNameToStrW(X509_ASN_ENCODING, &cert.Subject, format, Some(&mut subject));
                String::from_utf16_lossy(&subject[..(len as usize).saturating_sub(1)])
            })
        }
    });

    data.dwStateAction = WTD_STATEACTION_CLOSE;
    // SAFETY: Same as above, this releases the provider state of the first call.
    unsafe {
        WinVerifyTrust(
            HWND::default(),
            &mut action,
            (&raw mut data).cast::<c_void>(),
        )
    };

    anyhow::ensure!(status == 0, "`WinVerifyTrust` failed: {status:#010x}");
    let signer = signer
        .flatten()
        .context("Signature has no signer certificate")?;
    anyhow::ensure!(
        signer == windows_package_identity::PUBLISHER,
        "Signed by `{signer}` instead of Firezone"
    );

    Ok(())
}

/// The `UpgradeCode` in `win_files/main.wxs`.
const UPGRADE_CODE: &str = "{8AEF9B86-7239-57FE-9F44-5E8928AAA545}";

/// Checks that the MSI installs `version` of the GUI client.
///
/// Firezone's signature is also on its older MSIs and on other products' MSIs.
fn verify_msi_properties(path: &std::path::Path, version: &Version) -> Result<()> {
    let mut db = Owned::<MSIHANDLE>::default();
    // SAFETY: The path outlives the call and `db` takes ownership of the handle it receives.
    WIN32_ERROR(unsafe { MsiOpenDatabaseW(&HSTRING::from(path), MSIDBOPEN_READONLY, &mut *db) })
        .ok()
        .context("Failed to open MSI database")?;

    let upgrade_code = msi_property(*db, "UpgradeCode")?;
    anyhow::ensure!(
        upgrade_code.eq_ignore_ascii_case(UPGRADE_CODE),
        "`UpgradeCode` is `{upgrade_code}` instead of the GUI client's"
    );
    let product_version = msi_property(*db, "ProductVersion")?;
    anyhow::ensure!(
        product_version
            .parse::<Version>()
            .is_ok_and(|v| v == *version),
        "`ProductVersion` is `{product_version}` instead of `{version}`"
    );

    Ok(())
}

fn msi_property(db: MSIHANDLE, name: &str) -> Result<String> {
    let query = HSTRING::from(format!(
        "SELECT `Value` FROM `Property` WHERE `Property` = '{name}'"
    ));
    let mut view = Owned::<MSIHANDLE>::default();
    let mut record = Owned::<MSIHANDLE>::default();
    let mut value = [0u16; 64];
    let mut len = value.len() as u32;

    // SAFETY: `db` is an open database, `query` outlives the call and `view` and `record` take
    // ownership of the handles they receive. `len` is the capacity of `value` in characters,
    // which bounds what `MsiRecordGetStringW` writes, including the terminating null.
    unsafe {
        WIN32_ERROR(MsiDatabaseOpenViewW(db, &query, &mut *view)).ok()?;
        WIN32_ERROR(MsiViewExecute(*view, MSIHANDLE::default())).ok()?;
        WIN32_ERROR(MsiViewFetch(*view, &mut *record)).ok()?;
        WIN32_ERROR(MsiRecordGetStringW(
            *record,
            1,
            Some(PWSTR(value.as_mut_ptr())),
            Some(&mut len),
        ))
        .ok()?;
    }

    Ok(String::from_utf16_lossy(&value[..len as usize]))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[expect(clippy::print_stdout, reason = "We want to see the output in the test")]
    fn get_username_of_current_process() {
        let process_token = ProcessToken::our_process().unwrap();
        let username = process_token.username().unwrap(); // If this doesn't panic, we are good.

        println!("Running as user: {username}")
    }

    #[test]
    fn rejects_unsigned_file() {
        let unsigned = std::env::current_exe().unwrap();

        let error = verify_signature(&unsigned, Revocation::Online).unwrap_err();

        assert!(
            error.to_string().contains("`WinVerifyTrust` failed"),
            "{error:#}"
        );
    }

    #[test]
    fn rejects_file_signed_by_someone_else() {
        // Unlike most binaries in `System32`, which are signed through a catalog, Edge carries its own signature.
        let edge = PathBuf::from(std::env::var_os("ProgramFiles(x86)").unwrap())
            .join(r"Microsoft\Edge\Application\msedge.exe");

        let error = verify_signature(&edge, Revocation::Online).unwrap_err();

        assert!(
            error.to_string().contains("instead of Firezone"),
            "{error:#}"
        );
    }
}
