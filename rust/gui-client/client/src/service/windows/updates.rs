use crate::{
    settings::{load_advanced_settings, load_mdm_settings},
    updates,
};
use anyhow::{Context as _, Result};
use semver::Version;
use std::path::PathBuf;
use std::{
    ffi::c_void, mem::size_of, os::windows::process::CommandExt as _, sync::LazyLock,
    time::Duration,
};
use windows::{
    Win32::{
        Foundation::WIN32_ERROR,
        System::{
            ApplicationInstallationAndServicing::{
                MSIDBOPEN_READONLY, MSIHANDLE, MsiDatabaseOpenViewW, MsiOpenDatabaseW,
                MsiRecordGetStringW, MsiViewExecute, MsiViewFetch,
            },
            Threading::DETACHED_PROCESS,
        },
    },
    core::{HSTRING, Owned, PWSTR},
};

static DEBUG_UPDATE_CHECK: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// Pretends to be version 1.0.0, checks for updates right away and then every 30 seconds,
/// and installs a downloaded update at startup regardless of uptime.
pub fn enable_debug_update_check() {
    DEBUG_UPDATE_CHECK.store(true, std::sync::atomic::Ordering::Relaxed);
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
