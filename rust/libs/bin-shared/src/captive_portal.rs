use std::{net::SocketAddr, pin::Pin, sync::Arc, task::Poll, time::Duration};

use anyhow::{Context as _, Result};
use futures::{FutureExt as _, future::BoxFuture};
use socket_factory::{SocketFactory, TcpSocket};
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _, BufReader};

const HOST: &str = "connectivitycheck.gstatic.com";
const PATH: &str = "/generate_204";
const PROBE_TIMEOUT: Duration = Duration::from_secs(5);
const RECHECK_INTERVAL: Duration = Duration::from_secs(5);

/// Detects a captive portal and says when to pause and resume the tunnel.
///
/// Probes go out through a tunnel-bypassing socket factory, so they reach the physical
/// network even while the Internet Resource routes all traffic into the tunnel.
/// It keeps the latest TUN config so the tunnel can be restored on resume.
pub struct Detector<T> {
    socket_factory: Arc<dyn SocketFactory<TcpSocket>>,
    probe: Option<BoxFuture<'static, Result<Probe>>>,
    state: State,
    tun_config: Option<T>,
}

pub enum Event<T> {
    /// Remove the routes and stop controlling DNS so the sign-in page can load.
    Pause,
    /// Apply the latest TUN config again, if there is one, and reset the session.
    Resume(Option<T>),
}

enum State {
    Online,
    Paused {
        recheck: Pin<Box<tokio::time::Sleep>>,
    },
}

#[derive(Debug, PartialEq)]
enum Probe {
    Online,
    CaptivePortal,
}

impl<T> Detector<T>
where
    T: Clone,
{
    pub fn new(socket_factory: Arc<dyn SocketFactory<TcpSocket>>) -> Self {
        Self {
            socket_factory,
            probe: None,
            state: State::Online,
            tun_config: None,
        }
    }

    /// Starts a probe, unless one is already running.
    pub fn check(&mut self) {
        if self.probe.is_some() {
            return;
        }

        self.probe = Some(probe(self.socket_factory.clone()).boxed());
    }

    /// Forgets the state of the previous session.
    pub fn reset(&mut self) {
        self.probe = None;
        self.state = State::Online;
        self.tun_config = None;
    }

    /// Stores `config` and returns it to be applied, unless the tunnel is paused.
    pub fn update_tun_config(&mut self, config: T) -> Option<T> {
        self.tun_config = Some(config.clone());

        match self.state {
            State::Online => Some(config),
            State::Paused { .. } => {
                tracing::debug!("Holding back TUN config behind captive portal");

                None
            }
        }
    }

    pub fn poll_next(&mut self, cx: &mut std::task::Context<'_>) -> Poll<Event<T>> {
        loop {
            if let Some(probe) = self.probe.as_mut() {
                let Poll::Ready(result) = probe.poll_unpin(cx) else {
                    return Poll::Pending;
                };
                self.probe = None;

                match (result, &mut self.state) {
                    (Ok(Probe::CaptivePortal), State::Online) => {
                        tracing::info!("Detected captive portal; pausing tunnel");

                        self.state = State::Paused {
                            recheck: Box::pin(tokio::time::sleep(RECHECK_INTERVAL)),
                        };

                        return Poll::Ready(Event::Pause);
                    }
                    (Ok(Probe::Online), State::Paused { .. }) => {
                        tracing::info!("Captive portal is gone; resuming tunnel");

                        self.state = State::Online;

                        return Poll::Ready(Event::Resume(self.tun_config.clone()));
                    }
                    (Ok(Probe::CaptivePortal), State::Paused { recheck }) => {
                        recheck
                            .as_mut()
                            .reset(tokio::time::Instant::now() + RECHECK_INTERVAL);
                    }
                    (Err(e), State::Paused { recheck }) => {
                        tracing::debug!("Failed to probe for captive portal: {e:#}");

                        recheck
                            .as_mut()
                            .reset(tokio::time::Instant::now() + RECHECK_INTERVAL);
                    }
                    (Err(e), State::Online) => {
                        tracing::debug!("Failed to probe for captive portal: {e:#}");
                    }
                    (Ok(Probe::Online), State::Online) => {}
                }
            }

            let State::Paused { recheck } = &mut self.state else {
                return Poll::Pending;
            };
            if recheck.as_mut().poll(cx).is_pending() {
                return Poll::Pending;
            }

            self.check();
        }
    }
}

async fn probe(socket_factory: Arc<dyn SocketFactory<TcpSocket>>) -> Result<Probe> {
    let probe = tokio::time::timeout(PROBE_TIMEOUT, async {
        let addresses = tunnel_bypass_resolver::resolve(HOST).await?;

        let mut result = Err(anyhow::anyhow!("No address for {HOST}"));
        for address in addresses {
            result = probe_address(&*socket_factory, SocketAddr::new(address, 80)).await;

            if result.is_ok() {
                break;
            }
        }

        result
    })
    .await
    .context("Timed out probing for captive portal")??;

    Ok(probe)
}

/// Sends an HTTP request that answers with `204` only on an open network.
///
/// A captive portal intercepts it and answers with its sign-in page or a redirect.
async fn probe_address(
    socket_factory: &dyn SocketFactory<TcpSocket>,
    address: SocketAddr,
) -> Result<Probe> {
    let mut stream = socket_factory
        .bind(address)?
        .connect(address)
        .await
        .with_context(|| format!("Failed to connect to {address}"))?;

    stream
        .write_all(
            format!("GET {PATH} HTTP/1.1\r\nHost: {HOST}\r\nConnection: close\r\n\r\n").as_bytes(),
        )
        .await
        .context("Failed to send probe")?;

    let mut status_line = String::new();
    BufReader::new(stream.take(512))
        .read_line(&mut status_line)
        .await
        .context("Failed to read probe response")?;

    let status = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|status| status.parse::<u16>().ok())
        .with_context(|| format!("Invalid HTTP status line: {status_line:?}"))?;

    let probe = match status {
        204 => Probe::Online,
        200..=399 | 511 => Probe::CaptivePortal,
        _ => anyhow::bail!("Unexpected HTTP status {status}"),
    };

    Ok(probe)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn no_content_is_online() {
        let address = serve("HTTP/1.1 204 No Content\r\n\r\n").await;

        let probe = probe_address(&socket_factory::tcp, address).await.unwrap();

        assert_eq!(probe, Probe::Online);
    }

    #[tokio::test]
    async fn redirect_is_captive_portal() {
        let address = serve("HTTP/1.1 302 Found\r\nLocation: http://login.example\r\n\r\n").await;

        let probe = probe_address(&socket_factory::tcp, address).await.unwrap();

        assert_eq!(probe, Probe::CaptivePortal);
    }

    async fn serve(response: &'static str) -> SocketAddr {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();

        tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut request = [0; 1024];
            let _ = stream.read(&mut request).await.unwrap();
            stream.write_all(response.as_bytes()).await.unwrap();
        });

        address
    }
}
