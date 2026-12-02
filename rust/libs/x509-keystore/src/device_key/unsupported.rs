use std::{path::Path, sync::Arc};

use anyhow::Result;
use x509_credential::DeviceKey;

#[expect(clippy::unnecessary_wraps, reason = "Matches the Linux API")]
pub(super) fn load_or_create(_: &Path) -> Result<Option<Arc<dyn DeviceKey>>> {
    Ok(None)
}
