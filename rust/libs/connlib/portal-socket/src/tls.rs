//! Assembling the TLS configuration for the portal connection.
//!
//! Only a connection that presents a client certificate needs one built here; without a certificate `tokio-tungstenite` builds an equivalent configuration itself.
//! Keeping the assembly in this crate is what stops a client certificate from also deciding how the portal is verified.

use std::{
    sync::Arc,
    task::{Context, Poll},
};

use client_tls_identity::{ClientTlsIdentity, IdentitySource, IssueError};
use jiff::Timestamp;
use tokio::sync::watch;
use url::Url;

use crate::{Error, LoginUrl, LoginUrlError};

/// The client authentication to offer during a portal TLS handshake.
///
/// A managed identity takes precedence over one that an [`IdentitySource`] issues. The source
/// keeps renewing its identity in the background, so the device can fall back to it once there is
/// no managed identity at startup.
pub struct ClientTlsAuth {
    managed: Option<ClientTlsIdentity>,
    issued: Option<Box<dyn IdentitySource>>,
    selected: watch::Sender<Selected>,
}

#[derive(Clone)]
enum Selected {
    Pending,
    None,
    Identity(ClientTlsIdentity, Arc<rustls::ClientConfig>),
}

impl ClientTlsAuth {
    /// Prepares portal connections without a client certificate.
    pub fn none() -> Self {
        Self {
            managed: None,
            issued: None,
            selected: watch::Sender::new(Selected::Pending),
        }
    }

    /// Prepares portal connections with the managed identity if there is one, or else with the
    /// identities that `issued` provides.
    ///
    /// # Errors
    ///
    /// Returns an error if the crypto provider does not support the default protocol versions.
    pub fn new(
        managed: Option<&ClientTlsIdentity>,
        issued: Option<Box<dyn IdentitySource>>,
    ) -> Result<Self, ClientTlsAuthError> {
        if let Some(managed) = managed {
            build_client_config(managed)?;
        }

        Ok(Self {
            managed: managed.cloned(),
            issued,
            selected: watch::Sender::new(Selected::Pending),
        })
    }

    /// Returns the URL to dial: the mTLS endpoint if connections present a client certificate.
    pub(super) fn dial_url<TFinish>(
        &self,
        login: &LoginUrl<TFinish>,
        params: TFinish,
    ) -> Result<Url, LoginUrlError<url::ParseError>>
    where
        TFinish: IntoIterator<Item = (&'static str, String)>,
    {
        match (&self.managed, &self.issued) {
            (None, None) => Ok(login.token_url(params)),
            (Some(_), _) => login.mtls_url(params),
            (None, Some(_)) => login.mtls_url(params),
        }
    }

    /// Drives the issued identities and selects the client certificate to present.
    pub(super) fn poll(&mut self, cx: &mut Context<'_>) -> Result<(), Error> {
        let issued = self
            .issued
            .as_mut()
            .map(|source| poll_source(source.as_mut(), cx));

        let identity = match (&self.managed, issued) {
            (Some(managed), Some(Err(e))) => {
                tracing::debug!("Failed to get an issued identity: {e}");
                self.issued = None;

                Some(managed.clone())
            }
            (Some(managed), _) => Some(managed.clone()),
            (None, None) => None,
            (None, Some(Err(IssueError::InvalidToken))) => return Err(Error::InvalidToken),
            (None, Some(Err(IssueError::Rejected(reason)))) => {
                return Err(Error::EnrollmentFailed(reason));
            }
            (None, Some(Ok(()))) => {
                let Some(identity) = self.current_issued() else {
                    self.selected.send_replace(Selected::Pending);
                    return Ok(());
                };

                Some(identity)
            }
        };

        let Some(identity) = identity else {
            self.selected.send_replace(Selected::None);
            return Ok(());
        };
        if let Selected::Identity(current, _) = &*self.selected.borrow()
            && current.is(&identity)
        {
            return Ok(());
        }

        let config =
            build_client_config(&identity).map_err(|e| Error::InvalidConfiguration(e.into()))?;
        self.selected
            .send_replace(Selected::Identity(identity, config));

        Ok(())
    }

    /// Stops presenting the current certificate because the portal refused it.
    ///
    /// Only an issued certificate can be replaced, so a refusal of the managed one changes nothing.
    pub(super) fn reject(&mut self) {
        let Selected::Identity(rejected, _) = self.selected.borrow().clone() else {
            return;
        };
        let Some(source) = &mut self.issued else {
            return;
        };
        let Some((current, _)) = source.identity() else {
            return;
        };
        if !current.is(&rejected) {
            return;
        }

        tracing::info!("The portal refused the issued client certificate");
        source.reject();
    }

    /// Returns the rustls configuration for the next connection, once a certificate is selected.
    pub(super) fn client_config(
        &self,
    ) -> impl Future<Output = Option<Arc<rustls::ClientConfig>>> + Send + use<> {
        let mut selected = self.selected.subscribe();

        async move {
            loop {
                match &*selected.borrow_and_update() {
                    Selected::Pending => {}
                    Selected::None => return None,
                    Selected::Identity(_, config) => return Some(config.clone()),
                }

                // The sender lives as long as the portal socket, which drops this future first.
                if selected.changed().await.is_err() {
                    std::future::pending::<()>().await;
                }
            }
        }
    }

    /// Returns the issued identity, unless it has expired.
    fn current_issued(&self) -> Option<ClientTlsIdentity> {
        let (identity, not_after) = self.issued.as_ref()?.identity()?;
        if Timestamp::now() >= not_after {
            return None;
        }

        Some(identity)
    }
}

#[derive(Debug, thiserror::Error)]
#[error("Failed to build the portal TLS configuration")]
pub struct ClientTlsAuthError(#[from] rustls::Error);

/// Drives `source` until it has nothing more to do for now.
fn poll_source(source: &mut dyn IdentitySource, cx: &mut Context<'_>) -> Result<(), IssueError> {
    loop {
        match source.poll(cx) {
            Poll::Ready(Ok(())) => {}
            Poll::Ready(Err(e)) => return Err(e),
            Poll::Pending => return Ok(()),
        }
    }
}

fn build_client_config(
    certificate: &ClientTlsIdentity,
) -> Result<Arc<rustls::ClientConfig>, ClientTlsAuthError> {
    let config = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::aws_lc_rs::default_provider(),
    ))
    .with_safe_default_protocol_versions()?
    .with_root_certificates(root_store())
    .with_client_cert_resolver(certificate.resolver());

    Ok(Arc::new(config))
}

/// The roots bundled with the binary.
#[cfg(not(system_certs))]
fn root_store() -> rustls::RootCertStore {
    rustls::RootCertStore {
        roots: webpki_roots::TLS_SERVER_ROOTS.to_vec(),
    }
}

/// The roots the platform trusts.
#[cfg(system_certs)]
fn root_store() -> rustls::RootCertStore {
    let native = rustls_native_certs::load_native_certs();

    for error in &native.errors {
        tracing::warn!("Failed to load a native root certificate: {error}");
    }

    let mut store = rustls::RootCertStore::empty();
    let (added, ignored) = store.add_parsable_certificates(native.certs);

    tracing::debug!(%added, %ignored, "Loaded native root certificates");

    store
}

#[cfg(test)]
mod tests {
    use std::{
        sync::{Mutex, MutexGuard},
        task::Waker,
    };

    use jiff::SignedDuration;

    use super::*;

    #[tokio::test]
    async fn with_certificate_returns_tls_configuration() {
        let mut auth = ClientTlsAuth::new(Some(&certificate()), None).unwrap();
        poll(&mut auth).unwrap();

        assert!(
            auth.client_config()
                .await
                .unwrap()
                .client_auth_cert_resolver
                .has_certs()
        );
    }

    #[tokio::test]
    async fn without_certificate_has_no_tls_configuration() {
        let mut auth = ClientTlsAuth::none();
        poll(&mut auth).unwrap();

        assert!(auth.client_config().await.is_none());
    }

    #[test]
    fn a_managed_certificate_takes_precedence() {
        let managed = certificate();
        let mut auth =
            ClientTlsAuth::new(Some(&managed), Some(Box::new(FakeSource::valid()))).unwrap();

        assert!(presented(&mut auth).is(&managed));
    }

    #[test]
    fn keeps_renewing_the_issued_certificate_behind_a_managed_one() {
        let source = FakeSource::default();
        let mut auth =
            ClientTlsAuth::new(Some(&certificate()), Some(Box::new(source.clone()))).unwrap();

        poll(&mut auth).unwrap();

        assert_eq!(source.state().polls, 1);
    }

    #[test]
    fn a_rejection_of_the_managed_certificate_keeps_the_issued_one() {
        let source = FakeSource::valid();
        let mut auth =
            ClientTlsAuth::new(Some(&certificate()), Some(Box::new(source.clone()))).unwrap();
        poll(&mut auth).unwrap();

        auth.reject();

        assert!(source.state().certificate.is_some());
    }

    #[test]
    fn an_issue_error_behind_a_managed_certificate_is_not_reported() {
        let managed = certificate();
        let mut auth = ClientTlsAuth::new(
            Some(&managed),
            Some(Box::new(FakeSource::failing(IssueError::InvalidToken))),
        )
        .unwrap();

        assert!(presented(&mut auth).is(&managed));
    }

    #[test]
    fn an_issue_error_without_a_managed_certificate_is_reported() {
        let mut auth = issued_by(FakeSource::failing(IssueError::InvalidToken));

        assert!(matches!(poll(&mut auth), Err(Error::InvalidToken)));
    }

    #[test]
    fn waits_for_the_source_to_issue_a_certificate() {
        let mut auth = issued_by(FakeSource::default());

        assert!(matches!(poll(&mut auth).unwrap(), Selected::Pending));
    }

    #[test]
    fn waits_for_a_replacement_of_an_expired_certificate() {
        let mut auth = issued_by(FakeSource::with(
            Timestamp::now() - SignedDuration::from_secs(1),
        ));

        assert!(matches!(poll(&mut auth).unwrap(), Selected::Pending));
    }

    #[test]
    fn presents_the_issued_certificate() {
        let source = FakeSource::valid();
        let issued = source.state().certificate.clone().unwrap().0;
        let mut auth = issued_by(source);

        assert!(presented(&mut auth).is(&issued));
    }

    #[test]
    fn a_rejection_discards_the_issued_certificate() {
        let mut auth = issued_by(FakeSource::valid());
        poll(&mut auth).unwrap();

        auth.reject();

        assert!(matches!(poll(&mut auth).unwrap(), Selected::Pending));
    }

    fn poll(auth: &mut ClientTlsAuth) -> Result<Selected, Error> {
        auth.poll(&mut Context::from_waker(Waker::noop()))?;

        Ok(auth.selected.borrow().clone())
    }

    fn presented(auth: &mut ClientTlsAuth) -> ClientTlsIdentity {
        let Selected::Identity(identity, _) = poll(auth).unwrap() else {
            panic!("an identity is presented");
        };

        identity
    }

    fn issued_by(source: FakeSource) -> ClientTlsAuth {
        ClientTlsAuth::new(None, Some(Box::new(source))).unwrap()
    }

    #[derive(Default, Clone)]
    struct FakeSource(Arc<Mutex<FakeState>>);

    #[derive(Default)]
    struct FakeState {
        certificate: Option<(ClientTlsIdentity, Timestamp)>,
        error: Option<IssueError>,
        polls: usize,
    }

    impl FakeSource {
        fn valid() -> Self {
            Self::with(Timestamp::now() + SignedDuration::from_secs(60))
        }

        fn with(not_after: Timestamp) -> Self {
            let source = Self::default();
            source.state().certificate = Some((certificate(), not_after));

            source
        }

        fn failing(error: IssueError) -> Self {
            let source = Self::default();
            source.state().error = Some(error);

            source
        }

        fn state(&self) -> MutexGuard<'_, FakeState> {
            self.0.lock().unwrap()
        }
    }

    impl IdentitySource for FakeSource {
        fn poll(&mut self, _: &mut Context<'_>) -> Poll<Result<(), IssueError>> {
            let mut state = self.state();
            state.polls += 1;

            match state.error.take() {
                Some(error) => Poll::Ready(Err(error)),
                None => Poll::Pending,
            }
        }

        fn identity(&self) -> Option<(ClientTlsIdentity, Timestamp)> {
            self.state().certificate.clone()
        }

        fn reject(&mut self) {
            self.state().certificate = None;
        }
    }

    #[tokio::test]
    async fn portal_tls_prefers_hybrid_key_exchange() {
        // Without a certificate, `tokio-tungstenite` builds its configuration from the process-default provider the binaries install.
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();

        let mut auth = ClientTlsAuth::new(Some(&certificate()), None).unwrap();
        poll(&mut auth).unwrap();
        let mtls = auth.client_config().await.unwrap();

        let default = Arc::new(
            rustls::ClientConfig::builder()
                .with_root_certificates(rustls::RootCertStore::empty())
                .with_no_client_auth(),
        );

        for config in [mtls, default] {
            let mut client =
                rustls::ClientConnection::new(config, "api.firezone.dev".try_into().unwrap())
                    .unwrap();
            let mut hello = Vec::new();
            client.write_tls(&mut hello).unwrap();

            let mut acceptor = rustls::server::Acceptor::default();
            acceptor.read_tls(&mut hello.as_slice()).unwrap();
            let accepted = acceptor.accept().unwrap().unwrap();

            assert_eq!(
                accepted.client_hello().named_groups().unwrap().first(),
                Some(&rustls::NamedGroup::X25519MLKEM768)
            );
        }
    }

    fn certificate() -> ClientTlsIdentity {
        ClientTlsIdentity::new(
            vec![rustls::pki_types::CertificateDer::from(vec![1, 2, 3])],
            Arc::new(StubKey),
        )
        .expect("a single-element chain should be accepted")
    }

    #[derive(Debug)]
    struct StubKey;

    impl client_tls_identity::PrivateKey for StubKey {
        fn supported_schemes(&self) -> Vec<rustls::SignatureScheme> {
            vec![rustls::SignatureScheme::ECDSA_NISTP256_SHA256]
        }

        fn algorithm(&self) -> rustls::SignatureAlgorithm {
            rustls::SignatureAlgorithm::ECDSA
        }

        fn sign(
            &self,
            _: rustls::SignatureScheme,
            _: &[u8],
        ) -> Result<Vec<u8>, client_tls_identity::SigningError> {
            unimplemented!("these tests never complete a handshake")
        }
    }
}
