#![cfg_attr(test, allow(clippy::unwrap_used))]
#![cfg_attr(test, allow(clippy::unwrap_in_result))]

pub mod updates;
mod uptime;
mod view;

pub use view::export_bindings;

// TODO: See how many of these we can make private.
pub mod auth;
pub mod controller;
pub mod deep_link;
pub mod dialog;
pub mod elevation;
pub mod gui;
pub mod launch_lock;
pub mod logging;
#[cfg(debug_assertions)]
pub mod mock_tunnel;
pub mod package_identity;
pub mod settings;

/// Bundle ID / App ID that the client uses to distinguish itself from other programs on the system
///
/// This should be identical to the `tauri.bundle.identifier` over in `tauri.conf.json`,
/// but sometimes I need to use this before Tauri has booted up, or in a place where
/// getting the Tauri app handle would be awkward.
///
/// Note: under the sparse MSIX identity this is *not* the
/// AppUserModelId Windows uses to label notifications; that is derived
/// from [`PACKAGE_FAMILY_NAME`] in `gui::os::notification_app_id`. It is
/// still used as the toast AUMID for un-packaged dev builds, which have
/// no package identity.
pub const BUNDLE_ID: &str = "dev.firezone.client";

#[cfg(target_os = "linux")]
pub use firezone_client_tunnel::firezone_client_group;
pub use firezone_client_tunnel::{FIREZONE_CLIENT_GROUP, NO_TELEMETRY, RELEASE, service};
pub use windows_package_identity::PACKAGE_FAMILY_NAME;
