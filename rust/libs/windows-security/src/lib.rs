//! Safe wrappers around the Windows security descriptor APIs.
//!
//! The crate confines all unsafe FFI to a small set of types so that callers
//! get a Rust-y interface that upholds Windows' lifetime and ownership
//! requirements (e.g. `LocalFree` on the buffer returned by
//! `ConvertStringSecurityDescriptorToSecurityDescriptorW`).
//!
//! Windows-only: builds to an empty rlib on other platforms so cross-platform
//! callers can simply gate their use sites with `cfg(windows)`.

#![cfg_attr(test, allow(clippy::unwrap_used))]
#![cfg(windows)]

pub mod pipe_dacl;

use anyhow::{Context as _, Result, ensure};
use std::{ffi::OsStr, os::windows::ffi::OsStrExt, path::Path, ptr};
use windows::{
    Win32::{
        Foundation::{ERROR_SUCCESS, HANDLE, HLOCAL, LocalFree},
        Security::{
            ACL,
            Authorization::{
                ConvertSecurityDescriptorToStringSecurityDescriptorW, ConvertSidToStringSidW,
                ConvertStringSecurityDescriptorToSecurityDescriptorW, GetNamedSecurityInfoW,
                SDDL_REVISION_1, SE_FILE_OBJECT, SetNamedSecurityInfoW,
            },
            DACL_SECURITY_INFORMATION, EqualSid, GetSecurityDescriptorDacl, GetTokenInformation,
            IsWellKnownSid, OWNER_SECURITY_INFORMATION, PROTECTED_DACL_SECURITY_INFORMATION,
            PSECURITY_DESCRIPTOR, PSID, TOKEN_QUERY, TOKEN_USER, TokenUser,
            WinBuiltinAdministratorsSid, WinLocalSystemSid,
        },
        System::Threading::{GetCurrentProcess, OpenProcessToken},
    },
    core::{BOOL, Owned, PCWSTR, PWSTR},
};

/// Owned wrapper around a `PSECURITY_DESCRIPTOR` allocated by
/// `ConvertStringSecurityDescriptorToSecurityDescriptorW`.
///
/// The only constructor, [`Self::from_sddl`], guarantees that the inner
/// pointer was returned by that API. This upholds the safety invariant of the
/// [`Drop`] impl, which calls `LocalFree`.
pub struct SecurityDescriptor(PSECURITY_DESCRIPTOR);

impl SecurityDescriptor {
    /// Parses an SDDL string into an owned security descriptor.
    ///
    /// See [SDDL for Conditional ACEs](https://learn.microsoft.com/en-us/windows/win32/secauthz/security-descriptor-string-format).
    pub fn from_sddl(sddl: &str) -> Result<Self> {
        let sddl = wide(sddl);
        let mut descriptor = PSECURITY_DESCRIPTOR::default();

        // SAFETY: `sddl` is null-terminated by `wide` and `&mut descriptor` is
        // a valid out-pointer to a stack-allocated value. On success,
        // `descriptor` is set to a buffer that we own and that will be released
        // by our `Drop` impl.
        unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                PCWSTR(sddl.as_ptr()),
                SDDL_REVISION_1,
                &mut descriptor,
                None,
            )
        }
        .context("Failed to build Windows security descriptor from SDDL")?;

        Ok(Self(descriptor))
    }

    /// Applies this security descriptor's DACL to the named file or directory,
    /// replacing any inherited ACEs.
    pub fn apply_to_path(&self, path: &Path) -> Result<()> {
        let dacl = self.dacl()?;
        let path_wide = wide(path.as_os_str());
        let security_info = DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION;

        // SAFETY: `path_wide` is null-terminated, `dacl` borrows from `self`'s
        // buffer (which lives for this call), and Windows does not retain any
        // of these pointers after the call returns.
        let err = unsafe {
            SetNamedSecurityInfoW(
                PCWSTR(path_wide.as_ptr()),
                SE_FILE_OBJECT,
                security_info,
                None,
                None,
                Some(dacl),
                None,
            )
        };

        if err != ERROR_SUCCESS {
            return Err(std::io::Error::from_raw_os_error(err.0 as i32))
                .with_context(|| format!("Failed to set Windows DACL on `{}`", path.display()));
        }

        Ok(())
    }

    /// Returns the raw `PSECURITY_DESCRIPTOR` for use in
    /// `SECURITY_ATTRIBUTES::lpSecurityDescriptor` when creating a kernel
    /// object (named pipe, mutex, file, ...).
    ///
    /// The kernel copies the descriptor when the kernel object is created, so
    /// `self` may be dropped after the syscall returns.
    pub fn as_raw(&self) -> PSECURITY_DESCRIPTOR {
        self.0
    }

    fn dacl(&self) -> Result<*const ACL> {
        let mut dacl_present = BOOL::default();
        let mut dacl_defaulted = BOOL::default();
        let mut dacl: *mut ACL = ptr::null_mut();

        // SAFETY: `self.0` is a valid security descriptor (only constructed
        // via `from_sddl`). The other arguments are valid out-pointers into
        // local variables.
        unsafe {
            GetSecurityDescriptorDacl(self.0, &mut dacl_present, &mut dacl, &mut dacl_defaulted)
        }
        .context("Failed to get DACL from Windows security descriptor")?;

        ensure!(
            dacl_present.as_bool(),
            "Windows security descriptor has no DACL"
        );
        // A `NULL` DACL with `dacl_present == TRUE` semantically means
        // "unrestricted access" — distinct from "no DACL set". We never
        // want to propagate that to `SetNamedSecurityInfoW`.
        ensure!(
            !dacl.is_null(),
            "Windows security descriptor has a NULL DACL"
        );

        Ok(dacl)
    }
}

impl Drop for SecurityDescriptor {
    fn drop(&mut self) {
        // SAFETY: `self.0` was allocated by
        // `ConvertStringSecurityDescriptorToSecurityDescriptorW` (the only
        // constructor of `Self`) and must be released with `LocalFree`.
        unsafe {
            LocalFree(Some(HLOCAL(self.0.0)));
        }
    }
}

/// Returns the DACL of the named file or directory in SDDL form, e.g.
/// `D:PAI(A;;FA;;;SY)`.
pub fn dacl_sddl_for_path(path: &Path) -> Result<String> {
    let path_wide = wide(path.as_os_str());
    let mut descriptor = PSECURITY_DESCRIPTOR::default();

    // SAFETY: `path_wide` is null-terminated and `&mut descriptor` is a valid
    // out-pointer. On success, `descriptor` is set to a buffer that we release
    // with `LocalFree` below.
    let err = unsafe {
        GetNamedSecurityInfoW(
            PCWSTR(path_wide.as_ptr()),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            None,
            None,
            None,
            None,
            &mut descriptor,
        )
    };

    if err != ERROR_SUCCESS {
        return Err(std::io::Error::from_raw_os_error(err.0 as i32))
            .with_context(|| format!("Failed to get Windows DACL of `{}`", path.display()));
    }

    let mut out = PWSTR(ptr::null_mut());

    // SAFETY: `descriptor` is a valid security descriptor and `&mut out` is a
    // valid out-pointer. On success, Windows allocates `out` with `LocalAlloc`.
    let converted = unsafe {
        ConvertSecurityDescriptorToStringSecurityDescriptorW(
            descriptor,
            SDDL_REVISION_1,
            DACL_SECURITY_INFORMATION,
            &mut out,
            None,
        )
    };

    let sddl = converted
        .context("Failed to convert Windows security descriptor to SDDL")
        .and_then(|()| {
            // SAFETY: On success, `out` points to a null-terminated wide string.
            unsafe { out.to_string() }.context("SDDL is not valid UTF-16")
        });

    // SAFETY: Both buffers were allocated by Windows with `LocalAlloc` (or are
    // NULL) and no pointer derived from them is used after this.
    unsafe {
        LocalFree(Some(HLOCAL(out.0.cast())));
        LocalFree(Some(HLOCAL(descriptor.0)));
    }

    sddl
}

/// The owner of a file or directory.
///
/// A DACL does not protect an object from its owner, who can always change
/// the DACL again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Owner {
    /// The `LocalSystem` account.
    LocalSystem,
    /// The `BUILTIN\Administrators` group.
    BuiltinAdministrators,
    /// The user this process runs as.
    CurrentUser,
    /// Any other account or group, as a SID string like `S-1-5-32-545`.
    Other(String),
}

/// Returns the owner of the named file or directory, following links.
pub fn owner_of(path: &Path) -> Result<Owner> {
    let path_wide = wide(path.as_os_str());
    let mut sid = PSID::default();
    let mut descriptor = PSECURITY_DESCRIPTOR::default();

    // SAFETY: `path_wide` is null-terminated and the other arguments are
    // out-pointers to stack locals. On success, Windows allocates
    // `descriptor` (released with `LocalFree` below) and points `sid` into it.
    let err = unsafe {
        GetNamedSecurityInfoW(
            PCWSTR(path_wide.as_ptr()),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION,
            Some(&mut sid),
            None,
            None,
            None,
            &mut descriptor,
        )
    };
    if err != ERROR_SUCCESS {
        return Err(std::io::Error::from_raw_os_error(err.0 as i32))
            .with_context(|| format!("Failed to get the owner of `{}`", path.display()));
    }

    let owner = owner_from_sid(sid)
        .with_context(|| format!("Failed to read the owner of `{}`", path.display()));

    // SAFETY: `descriptor` was allocated by `GetNamedSecurityInfoW` and no
    // pointer derived from it is used after this.
    unsafe {
        LocalFree(Some(HLOCAL(descriptor.0)));
    }

    owner
}

/// Fails if the named file or directory is a link or owned by anyone other
/// than `LocalSystem`, `BUILTIN\Administrators` or the current user.
///
/// Users can create files and directories in `C:\ProgramData`, so only trust
/// ours if nobody else created them.
pub fn ensure_trusted_owner(path: &Path) -> Result<()> {
    let metadata = std::fs::symlink_metadata(path)
        .with_context(|| format!("Failed to read metadata of `{}`", path.display()))?;
    ensure!(
        !metadata.file_type().is_symlink(),
        "`{}` is a link; delete it and try again",
        path.display()
    );

    match owner_of(path)? {
        Owner::LocalSystem | Owner::BuiltinAdministrators | Owner::CurrentUser => Ok(()),
        Owner::Other(sid) => {
            anyhow::bail!(
                "`{}` is owned by `{sid}`; delete it and try again",
                path.display()
            )
        }
    }
}

fn owner_from_sid(sid: PSID) -> Result<Owner> {
    ensure!(!sid.0.is_null(), "No owner is set");

    // SAFETY: `sid` is a valid SID and Windows does not retain it.
    if unsafe { IsWellKnownSid(sid, WinLocalSystemSid) }.as_bool() {
        return Ok(Owner::LocalSystem);
    }
    // SAFETY: As above.
    if unsafe { IsWellKnownSid(sid, WinBuiltinAdministratorsSid) }.as_bool() {
        return Ok(Owner::BuiltinAdministrators);
    }

    let mut token = HANDLE::default();
    // SAFETY: `GetCurrentProcess` returns a pseudo handle and `&mut token` is
    // a valid out-pointer.
    unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) }
        .context("OpenProcessToken failed")?;
    // SAFETY: `OpenProcessToken` succeeded, so we own `token`.
    let token = unsafe { Owned::new(token) };

    // Room for a `TOKEN_USER` and the largest SID (68 bytes), as `u64`s to
    // keep it aligned.
    let mut buffer = [0u64; 16];
    let mut len = 0u32;
    // SAFETY: `buffer` has room for the `size_of_val(&buffer)` bytes we pass.
    unsafe {
        GetTokenInformation(
            *token,
            TokenUser,
            Some(buffer.as_mut_ptr().cast()),
            size_of_val(&buffer) as u32,
            &mut len,
        )
    }
    .context("GetTokenInformation failed")?;

    // SAFETY: On success, `buffer` starts with a `TOKEN_USER` whose SID points
    // into `buffer`, which lives until the end of this function.
    let user = unsafe { &*buffer.as_ptr().cast::<TOKEN_USER>() };

    // SAFETY: Both SIDs are valid for this call.
    if unsafe { EqualSid(sid, user.User.Sid) }.is_ok() {
        return Ok(Owner::CurrentUser);
    }

    Ok(Owner::Other(sid_to_string(sid)?))
}

fn wide(s: impl AsRef<OsStr>) -> Vec<u16> {
    s.as_ref().encode_wide().chain(Some(0)).collect()
}

/// Renders a `PSID` into its SDDL string form (`S-1-…`) by calling
/// `ConvertSidToStringSidW` and freeing the Windows-allocated buffer
/// with `LocalFree`.
pub(crate) fn sid_to_string(sid: PSID) -> Result<String> {
    let mut out = PWSTR(ptr::null_mut());
    // SAFETY: `sid` is a valid SID from a Windows API; `&mut out` is a valid
    // out-pointer. On success Windows allocates a wide string with
    // `LocalAlloc`, which we release with `LocalFree`.
    unsafe { ConvertSidToStringSidW(sid, &mut out) }.context("ConvertSidToStringSidW failed")?;
    ensure!(!out.0.is_null(), "ConvertSidToStringSidW returned NULL");

    // SAFETY: `out.0` points to a null-terminated wide string allocated by
    // Windows; we copy it into an owned `String` before freeing.
    let s = unsafe { out.to_string() }.context("ConvertSidToStringSidW returned invalid UTF-16")?;

    // SAFETY: `out` is the LocalAlloc-allocated buffer; release it.
    unsafe {
        let _ = LocalFree(Some(HLOCAL(out.0 as *mut _)));
    }

    Ok(s)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    /// SDDL with both protected DACL ACEs we want round-tripped through
    /// `from_sddl` -> `Drop`.
    const DACL_ONLY_SDDL: &str = "D:P(A;;FA;;;SY)(A;;FA;;;BA)";

    /// Permissive DACL we use in tests that need to actually apply a security
    /// descriptor. Granting Full Access to `WD` (Everyone) keeps the temp
    /// dir/file deletable by the test process during cleanup, regardless of
    /// whether tests run as Administrator.
    const PERMISSIVE_SDDL: &str = "D:(A;;FA;;;WD)";

    #[test]
    fn parse_dacl_only_sddl_does_not_crash() {
        // Exercises `ConvertStringSecurityDescriptorToSecurityDescriptorW`
        // and the `Drop` impl that calls `LocalFree`.
        SecurityDescriptor::from_sddl(DACL_ONLY_SDDL).unwrap();
    }

    #[test]
    fn parse_invalid_sddl_returns_err() {
        // Empty strings *do* parse successfully on Windows (they yield a
        // descriptor with no DACL/SACL set), so we only assert on garbage.
        assert!(SecurityDescriptor::from_sddl("not a valid SDDL").is_err());
    }

    #[test]
    fn apply_dacl_to_temp_dir() {
        let dir = tempdir().unwrap();

        SecurityDescriptor::from_sddl(PERMISSIVE_SDDL)
            .unwrap()
            .apply_to_path(dir.path())
            .unwrap();
    }

    #[test]
    fn apply_dacl_to_temp_file() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("firezone-id");
        std::fs::write(&path, "{}").unwrap();

        SecurityDescriptor::from_sddl(PERMISSIVE_SDDL)
            .unwrap()
            .apply_to_path(&path)
            .unwrap();
    }

    #[test]
    fn apply_dacl_to_missing_path_returns_err() {
        let dir = tempdir().unwrap();
        let missing = dir.path().join("does-not-exist");

        let result = SecurityDescriptor::from_sddl(PERMISSIVE_SDDL)
            .unwrap()
            .apply_to_path(&missing);
        assert!(result.is_err());
    }

    #[test]
    fn dacl_sddl_for_path_returns_applied_aces() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("token.txt");
        std::fs::write(&path, "").unwrap();

        SecurityDescriptor::from_sddl(PERMISSIVE_SDDL)
            .unwrap()
            .apply_to_path(&path)
            .unwrap();

        assert!(dacl_sddl_for_path(&path).unwrap().ends_with("(A;;FA;;;WD)"));
    }

    #[test]
    fn own_dir_is_owned_by_this_process() {
        let dir = tempdir().unwrap();

        // An elevated process creates objects owned by Administrators.
        assert!(matches!(
            owner_of(dir.path()).unwrap(),
            Owner::CurrentUser | Owner::BuiltinAdministrators
        ));
    }

    #[test]
    fn missing_path_has_no_owner() {
        let dir = tempdir().unwrap();

        assert!(owner_of(&dir.path().join("does-not-exist")).is_err());
    }

    #[test]
    fn program_data_is_owned_by_local_system() {
        let program_data = std::env::var_os("ProgramData").unwrap();

        assert_eq!(
            owner_of(Path::new(&program_data)).unwrap(),
            Owner::LocalSystem
        );
    }

    #[test]
    #[ignore = "Needs admin"]
    fn other_owner_is_returned_as_sid() {
        let dir = tempdir().unwrap();
        let status = std::process::Command::new("icacls")
            .arg(dir.path())
            .args(["/setowner", "*S-1-5-32-545"])
            .status()
            .unwrap();
        assert!(status.success());

        assert_eq!(
            owner_of(dir.path()).unwrap(),
            Owner::Other("S-1-5-32-545".to_owned())
        );
    }

    #[test]
    fn dropping_many_security_descriptors_does_not_crash() {
        // Hammer `Drop` to surface any double-free or use-after-free.
        for _ in 0..1024 {
            let _ = SecurityDescriptor::from_sddl(DACL_ONLY_SDDL).unwrap();
        }
    }

    #[test]
    fn as_raw_returns_descriptor_with_dacl() {
        let sd = SecurityDescriptor::from_sddl(DACL_ONLY_SDDL).unwrap();

        let raw = sd.as_raw();
        assert!(!raw.0.is_null());

        let mut dacl_present = BOOL::default();
        let mut dacl_defaulted = BOOL::default();
        let mut dacl: *mut ACL = ptr::null_mut();
        // SAFETY: `raw` came from a live `SecurityDescriptor`; the out-pointers
        // are valid and Windows does not retain them.
        unsafe {
            GetSecurityDescriptorDacl(raw, &mut dacl_present, &mut dacl, &mut dacl_defaulted)
        }
        .unwrap();

        assert!(dacl_present.as_bool());
        assert!(!dacl.is_null());
    }
}
