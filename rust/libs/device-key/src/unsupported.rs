use std::{path::Path, sync::Arc};

use anyhow::Result;

use crate::DeviceKey;

#[expect(clippy::unnecessary_wraps, reason = "Matches the other platforms")]
pub(super) fn load_or_create(_: &Path) -> Result<Option<Arc<dyn DeviceKey>>> {
    Ok(None)
}
