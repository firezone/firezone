//! The last version of Firezone that ran or that the user was told about, to tell them only once.

use anyhow::{Context as _, Result};
use semver::Version;
use std::path::{Path, PathBuf};
use tokio::fs;

/// Stores `ours` as the last version and returns the one it replaced.
///
/// Returns `None` if no version was stored or the stored one is unreadable.
pub(crate) async fn replace(path: &Path, ours: &Version) -> Option<Version> {
    let last = match fs::read_to_string(path).await {
        Ok(last) => Version::parse(last.trim())
            .inspect_err(|e| tracing::debug!(path = %path.display(), "Failed to parse the last version: {e}"))
            .ok(),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => {
            tracing::debug!(path = %path.display(), "Failed to read the last version: {e}");
            None
        }
    };

    if last.as_ref() != Some(ours)
        && let Err(e) = write(path, ours).await
    {
        tracing::warn!(path = %path.display(), "Failed to save the last version: {e:#}");
    }

    last
}

pub(crate) fn path(file_name: &str) -> Result<PathBuf> {
    let session_dir = known_dirs::session().context("Couldn't find session dir")?;

    Ok(session_dir.join(file_name))
}

async fn write(path: &Path, version: &Version) -> Result<()> {
    fs::create_dir_all(path.parent().context("Path should have a parent dir")?).await?;
    fs::write(path, version.to_string()).await?;

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn returns_the_version_it_replaced() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("session").join("last_version.txt");

        assert_eq!(replace(&path, &Version::new(1, 0, 0)).await, None);
        assert_eq!(
            replace(&path, &Version::new(1, 1, 0)).await,
            Some(Version::new(1, 0, 0))
        );
        assert_eq!(
            replace(&path, &Version::new(1, 1, 0)).await,
            Some(Version::new(1, 1, 0))
        );
    }
}
