use anyhow::{Context as _, Result, ensure};
use futures::StreamExt as _;
use hickory_resolver::net::DnsHandle as _;
use hickory_resolver::net::runtime::TokioRuntimeProvider;
use hickory_resolver::net::tcp::TcpClientStream;
use hickory_resolver::net::udp::UdpClientStream;
use hickory_resolver::proto::op::{DnsRequestOptions, Query, ResponseCode};
use hickory_resolver::proto::rr::{Name, RecordType};
use hickory_resolver::system_conf::read_system_conf;
use rand::rngs::StdRng;
use rand::seq::IndexedRandom as _;
use std::net::SocketAddr;
use std::time::Duration;

use super::Transport;

/// How long to wait for a response.
const TIMEOUT: Duration = Duration::from_secs(5);

/// Queries the system's DNS servers.
#[derive(Clone)]
pub struct Resolver {
    servers: Vec<SocketAddr>,
}

impl Resolver {
    pub fn from_system() -> Result<Self> {
        let (config, _) = read_system_conf().context("Failed to read system DNS config")?;
        let servers = config
            .name_servers()
            .iter()
            .map(|server| SocketAddr::new(server.ip, 53))
            .collect::<Vec<_>>();

        ensure!(!servers.is_empty(), "No DNS servers configured");

        Ok(Self { servers })
    }

    /// Sends a single query to a random server.
    ///
    /// Neither retries nor falls back to another server because that would hide a lost response.
    pub async fn lookup(
        &self,
        domain: Name,
        record_type: RecordType,
        transport: Transport,
        rng: &mut StdRng,
    ) -> Result<()> {
        let server = *self
            .servers
            .choose(rng)
            .expect("should have at least one server");

        let runtime = TokioRuntimeProvider::default(); // Dropping it cancels the connection.
        let client = match transport {
            Transport::Udp => UdpClientStream::builder(server, runtime.clone())
                .with_timeout(Some(TIMEOUT))
                .with_max_retries(1) // Includes the first attempt.
                .exchange(),
            Transport::Tcp => {
                TcpClientStream::exchange(server, None, TIMEOUT, None, runtime.clone())
                    .await
                    .with_context(|| format!("Failed to connect to {server}"))?
            }
        };

        let response = client
            .lookup(
                Query::query(domain, record_type),
                DnsRequestOptions::default(),
            )
            .next()
            .await
            .with_context(|| format!("No response from {server}"))?
            .with_context(|| format!("Query to {server} failed"))?;

        let code = response.response_code;

        ensure!(
            matches!(code, ResponseCode::NoError | ResponseCode::NXDomain),
            "{server} answered with {code}"
        );

        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use hickory_resolver::proto::op::Message;
    use rand::SeedableRng as _;
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
    use tokio::net::{TcpListener, UdpSocket};

    #[tokio::test]
    async fn answers_without_records_are_successful() {
        for transport in [Transport::Udp, Transport::Tcp] {
            lookup(ResponseCode::NoError, transport).await.unwrap();
            lookup(ResponseCode::NXDomain, transport).await.unwrap();
        }
    }

    #[tokio::test]
    async fn servfail_is_a_failure() {
        for transport in [Transport::Udp, Transport::Tcp] {
            let error = lookup(ResponseCode::ServFail, transport).await.unwrap_err();

            assert!(error.to_string().contains("answered with"), "{error:#}");
        }
    }

    /// Performs a lookup against a server that answers with `code` and no records.
    async fn lookup(code: ResponseCode, transport: Transport) -> Result<()> {
        let addr = match transport {
            Transport::Udp => {
                let socket = UdpSocket::bind("127.0.0.1:0").await.unwrap();
                let addr = socket.local_addr().unwrap();

                tokio::spawn(async move {
                    let mut buf = [0u8; 1500];
                    let (len, from) = socket.recv_from(&mut buf).await.unwrap();

                    socket
                        .send_to(&respond(&buf[..len], code), from)
                        .await
                        .unwrap();
                });

                addr
            }
            Transport::Tcp => {
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let addr = listener.local_addr().unwrap();

                tokio::spawn(async move {
                    let (mut stream, _) = listener.accept().await.unwrap();
                    let len = stream.read_u16().await.unwrap();
                    let mut buf = vec![0u8; usize::from(len)];
                    stream.read_exact(&mut buf).await.unwrap();

                    let response = respond(&buf, code);
                    stream.write_u16(response.len() as u16).await.unwrap();
                    stream.write_all(&response).await.unwrap();
                });

                addr
            }
        };

        Resolver {
            servers: vec![addr],
        }
        .lookup(
            "example.com.".parse().unwrap(),
            RecordType::SRV,
            transport,
            &mut StdRng::seed_from_u64(0),
        )
        .await
    }

    fn respond(request: &[u8], code: ResponseCode) -> Vec<u8> {
        let request = Message::from_vec(request).unwrap();

        let mut response = Message::response(request.metadata.id, request.metadata.op_code);
        response.add_query(request.queries[0].clone());
        response.metadata.response_code = code;

        response.to_vec().unwrap()
    }
}
