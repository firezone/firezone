use crate::Error;
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::Deserialize;
use sha2::Digest as _;
use std::{
    iter,
    marker::PhantomData,
    net::{Ipv4Addr, Ipv6Addr},
    str::FromStr as _,
};
use url::Url;
use uuid::Uuid;

// From https://man7.org/linux/man-pages/man2/gethostname.2.html
// SUSv2 guarantees that "Host names are limited to 255 bytes".
// POSIX.1 guarantees that "Host names (not including the
// terminating null byte) are limited to HOST_NAME_MAX bytes".  On
// Linux, HOST_NAME_MAX is defined with the value 64, which has been
// the limit since Linux 1.0 (earlier kernels imposed a limit of 8
// bytes)
//
// We are counting the nul-byte
#[cfg(not(target_os = "windows"))]
const HOST_NAME_MAX: usize = 256;

#[derive(Debug, Clone, Deserialize, Default)]
pub struct DeviceInfo {
    pub device_uuid: Option<String>,
    pub device_serial: Option<String>,
    pub identifier_for_vendor: Option<String>,
    pub firebase_installation_id: Option<String>,
}

#[derive(Clone)]
pub struct LoginUrl<TFinish> {
    url: Url,

    phantom: PhantomData<TFinish>,
}

#[derive(Debug, Clone)]
pub struct PublicKeyParam(pub [u8; 32]);

impl IntoIterator for PublicKeyParam {
    type Item = (&'static str, String);
    type IntoIter = std::iter::Once<Self::Item>;

    fn into_iter(self) -> Self::IntoIter {
        iter::once(("public_key", STANDARD.encode(self.0)))
    }
}

#[derive(Debug, Clone)]
pub struct NoParams;

impl IntoIterator for NoParams {
    type Item = (&'static str, String);
    type IntoIter = std::iter::Empty<Self::Item>;

    fn into_iter(self) -> Self::IntoIter {
        std::iter::empty()
    }
}

impl LoginUrl<PublicKeyParam> {
    pub fn client<E>(
        url: impl TryInto<Url, Error = E>,
        device_id: String,
        device_name: Option<String>,
        device_info: DeviceInfo,
    ) -> Result<Self, LoginUrlError<E>> {
        let url = url.try_into().map_err(LoginUrlError::InvalidUrl)?;

        let external_id = if uuid::Uuid::from_str(&device_id).is_ok() {
            hex::encode(sha2::Sha256::digest(device_id))
        } else {
            device_id
        };

        let device_name = device_name
            .or(get_host_name())
            .unwrap_or_else(|| Uuid::new_v4().to_string());

        let url = get_websocket_path(
            url,
            "client",
            Some("v5"),
            Some(external_id),
            Some(device_name),
            None,
            None,
            None,
            device_info,
        )?;

        Ok(LoginUrl {
            url,
            phantom: PhantomData,
        })
    }

    pub fn gateway<E>(
        url: impl TryInto<Url, Error = E>,
        device_id: String,
        device_serial: Option<String>,
        device_uuid: Option<String>,
    ) -> Result<Self, LoginUrlError<E>> {
        let external_id = if uuid::Uuid::from_str(&device_id).is_ok() {
            hex::encode(sha2::Sha256::digest(device_id))
        } else {
            device_id
        };

        let url = get_websocket_path(
            url.try_into().map_err(LoginUrlError::InvalidUrl)?,
            "gateway",
            Some("v4"),
            Some(external_id),
            None,
            None,
            None,
            None,
            DeviceInfo {
                device_serial,
                device_uuid,
                ..Default::default()
            },
        )?;

        Ok(LoginUrl {
            url,
            phantom: PhantomData,
        })
    }
}

impl LoginUrl<NoParams> {
    pub fn relay<E>(
        url: impl TryInto<Url, Error = E>,
        device_name: Option<String>,
        listen_port: u16,
        ipv4_address: Option<Ipv4Addr>,
        ipv6_address: Option<Ipv6Addr>,
    ) -> Result<Self, LoginUrlError<E>> {
        let url = get_websocket_path(
            url.try_into().map_err(LoginUrlError::InvalidUrl)?,
            "relay",
            Some("v2"),
            None,
            device_name,
            Some(listen_port),
            ipv4_address,
            ipv6_address,
            Default::default(),
        )?;

        Ok(LoginUrl {
            url,
            phantom: PhantomData,
        })
    }
}

impl<TFinish> LoginUrl<TFinish>
where
    TFinish: IntoIterator<Item = (&'static str, String)>,
{
    pub(super) fn to_url(
        &self,
        params: TFinish,
        client_tls_config: Option<&rustls::ClientConfig>,
    ) -> Result<Url, Error> {
        self.check_client_tls(client_tls_config)?;

        let mut url = self.url.clone();
        if client_tls_config.is_some() {
            // Hosted portals request client certificates on a separate host.
            let mtls_host = match url.host_str() {
                Some("api.firez.one") => Some("mtls.firez.one"),
                Some("api.firezone.dev") => Some("mtls.firezone.dev"),
                Some("eu.api.firezone.dev") => Some("eu.mtls.firezone.dev"),
                _ => None,
            };
            if let Some(host) = mtls_host {
                url.set_host(Some(host))
                    .map_err(|e| Error::InvalidConfiguration(e.into()))?;
            }
        }

        url.query_pairs_mut().extend_pairs(params);

        Ok(url)
    }
}

impl<TFinish> LoginUrl<TFinish> {
    /// Checks that the endpoint can present the client certificate, if configured.
    pub fn check_client_tls(
        &self,
        client_tls_config: Option<&rustls::ClientConfig>,
    ) -> Result<(), Error> {
        if client_tls_config.is_some() && self.url.scheme() != "wss" {
            return Err(Error::InvalidConfiguration(
                format!(
                    "scheme `{}` cannot present a client certificate; use https or wss",
                    self.url.scheme()
                )
                .into(),
            ));
        }

        Ok(())
    }

    pub fn base_url(&self) -> String {
        let mut url = self.url.clone();

        url.set_path("");
        url.set_query(None);

        url.to_string()
    }
}

#[derive(Debug, thiserror::Error)]
pub enum LoginUrlError<E> {
    #[error("invalid scheme `{0}`; only http(s) and ws(s) are allowed")]
    InvalidUrlScheme(String),
    #[error("failed to parse URL: {0}")]
    InvalidUrl(E),
    #[error("the url is missing a host")]
    MissingHost,
}

#[cfg(not(target_os = "windows"))]
fn get_host_name() -> Option<String> {
    let mut buf = [0; HOST_NAME_MAX];
    // SAFETY: we just allocated a buffer with that size
    if unsafe { libc::gethostname(buf.as_mut_ptr() as *mut _, HOST_NAME_MAX) } != 0 {
        return None;
    }

    String::from_utf8(buf.split(|c| *c == 0).next()?.to_vec()).ok()
}

/// Returns the hostname, or `None` if it's not valid UTF-8
#[cfg(target_os = "windows")]
fn get_host_name() -> Option<String> {
    hostname::get().ok().and_then(|x| x.into_string().ok())
}

fn get_websocket_path<E>(
    mut api_url: Url,
    mode: &str,
    api_version: Option<&str>,
    external_id: Option<String>,
    name: Option<String>,
    port: Option<u16>,
    ipv4_address: Option<Ipv4Addr>,
    ipv6_address: Option<Ipv6Addr>,
    device_info: DeviceInfo,
) -> Result<Url, LoginUrlError<E>> {
    set_ws_scheme(&mut api_url)?;
    if !api_url.has_host() {
        return Err(LoginUrlError::MissingHost);
    }

    {
        let mut paths = api_url
            .path_segments_mut()
            .map_err(|_| LoginUrlError::MissingHost)?;

        paths.pop_if_empty();
        paths.push(mode);
        if let Some(api_version) = api_version {
            paths.push(api_version);
        }
        paths.push("websocket");
    }

    {
        let mut query_pairs = api_url.query_pairs_mut();
        query_pairs.clear();

        if let Some(external_id) = external_id {
            query_pairs.append_pair("external_id", &external_id);
        }
        if let Some(name) = name {
            query_pairs.append_pair("name", &name);
        }
        if let Some(ipv4_address) = ipv4_address {
            query_pairs.append_pair("ipv4", &ipv4_address.to_string());
        }
        if let Some(ipv6_address) = ipv6_address {
            query_pairs.append_pair("ipv6", &ipv6_address.to_string());
        }
        if let Some(port) = port {
            query_pairs.append_pair("port", &port.to_string());
        }
        if let Some(device_serial) = device_info.device_serial {
            query_pairs.append_pair("device_serial", &device_serial);
        }
        if let Some(device_uuid) = device_info.device_uuid {
            query_pairs.append_pair("device_uuid", &device_uuid);
        }
        if let Some(identifier_for_vendor) = device_info.identifier_for_vendor {
            query_pairs.append_pair("identifier_for_vendor", &identifier_for_vendor);
        }
        if let Some(firebase_installation_id) = device_info.firebase_installation_id {
            query_pairs.append_pair("firebase_installation_id", &firebase_installation_id);
        }
    }

    Ok(api_url)
}

fn set_ws_scheme<E>(url: &mut Url) -> Result<(), LoginUrlError<E>> {
    let scheme = match url.scheme() {
        "http" | "ws" => "ws",
        "https" | "wss" => "wss",
        other => return Err(LoginUrlError::InvalidUrlScheme(other.to_owned())),
    };

    url.set_scheme(scheme)
        .map_err(|_| LoginUrlError::InvalidUrlScheme(scheme.to_owned()))?;

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::borrow::Cow;

    #[test]
    fn base_url_removes_params_and_path() {
        let login_url = LoginUrl::client(
            "wss://api.firez.one",
            "some-id".to_owned(),
            None,
            DeviceInfo::default(),
        )
        .unwrap();

        let base_url = login_url.base_url();

        assert_eq!(base_url, "wss://api.firez.one/")
    }

    #[test]
    fn client_uses_v5_endpoint() {
        let login_url = LoginUrl::client(
            "wss://api.firez.one",
            "some-id".to_owned(),
            Some("some-name".to_owned()),
            DeviceInfo::default(),
        )
        .unwrap();

        assert_eq!(
            login_url
                .to_url(PublicKeyParam([0; 32]), None)
                .unwrap()
                .path(),
            "/client/v5/websocket"
        )
    }

    #[test]
    fn gateway_uses_v4_endpoint_without_reporting_a_name() {
        let login_url = LoginUrl::gateway(
            "wss://api.firez.one",
            "some-id".to_owned(),
            Some("serial".to_owned()),
            Some("uuid".to_owned()),
        )
        .unwrap();
        let url = login_url.to_url(PublicKeyParam([0; 32]), None).unwrap();

        assert_eq!(url.path(), "/gateway/v4/websocket");
        assert_eq!(
            url.query_pairs()
                .collect::<std::collections::HashMap<_, _>>(),
            std::collections::HashMap::from([
                (Cow::Borrowed("external_id"), Cow::Borrowed("some-id")),
                (Cow::Borrowed("device_serial"), Cow::Borrowed("serial")),
                (Cow::Borrowed("device_uuid"), Cow::Borrowed("uuid")),
                (
                    Cow::Borrowed("public_key"),
                    Cow::Borrowed("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
                ),
            ])
        );
    }

    #[test]
    fn hosted_mtls_url_preserves_port_path_and_query() {
        let login = LoginUrl::client(
            "wss://api.firez.one:444/prefix",
            "some-id".to_owned(),
            Some("some-name".to_owned()),
            DeviceInfo::default(),
        )
        .unwrap();
        let params = PublicKeyParam([0; 32]);

        let url = login
            .to_url(params.clone(), Some(&client_tls_config()))
            .unwrap();
        let api_url = login.to_url(params, None).unwrap();

        assert_eq!(url.host_str(), Some("mtls.firez.one"));
        assert_eq!(url.port(), Some(444));
        assert_eq!(url.path(), "/prefix/client/v5/websocket");
        assert_eq!(url.query(), api_url.query());
        assert_eq!(api_url.host_str(), Some("api.firez.one"));
    }

    #[test]
    fn plaintext_requires_no_client_tls_config() {
        let login = LoginUrl::client(
            "http://localhost:8081",
            "some-id".to_owned(),
            Some("some-name".to_owned()),
            DeviceInfo::default(),
        )
        .unwrap();

        assert!(login.check_client_tls(None).is_ok());
        assert!(matches!(
            login.check_client_tls(Some(&client_tls_config())),
            Err(Error::InvalidConfiguration(_))
        ));
    }

    #[test]
    fn relay_uses_v2_endpoint() {
        let login_url = LoginUrl::relay(
            "wss://api.firez.one",
            Some("some-name".to_owned()),
            3478,
            None,
            None,
        )
        .unwrap();

        assert_eq!(
            login_url.to_url(NoParams, None).unwrap().path(),
            "/relay/v2/websocket"
        )
    }
    fn client_tls_config() -> rustls::ClientConfig {
        rustls::ClientConfig::builder_with_provider(std::sync::Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_root_certificates(rustls::RootCertStore::empty())
        .with_no_client_auth()
    }
}
