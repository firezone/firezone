use anyhow::{Context as _, Result, ensure};
use futures::StreamExt as _;
use hickory_resolver::net::DnsHandle as _;
use hickory_resolver::net::runtime::TokioRuntimeProvider;
use hickory_resolver::net::udp::UdpClientStream;
use hickory_resolver::proto::op::{DnsRequestOptions, Query, ResponseCode};
use hickory_resolver::proto::rr::{Name, RecordType};
use hickory_resolver::system_conf::read_system_conf;
use rand::rngs::StdRng;
use rand::seq::IndexedRandom as _;
use std::net::SocketAddr;

/// Queries the system's DNS servers over UDP.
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
        rng: &mut StdRng,
    ) -> Result<()> {
        let server = *self
            .servers
            .choose(rng)
            .expect("should have at least one server");

        let response = UdpClientStream::builder(server, TokioRuntimeProvider::default())
            .with_max_retries(1) // Includes the first attempt.
            .exchange()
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

    #[tokio::test]
    async fn answers_without_records_are_successful() {
        lookup(ResponseCode::NoError).await.unwrap();
        lookup(ResponseCode::NXDomain).await.unwrap();
    }

    #[tokio::test]
    async fn servfail_is_a_failure() {
        lookup(ResponseCode::ServFail).await.unwrap_err();
    }

    /// Performs a lookup against a server that answers with `code` and no records.
    async fn lookup(code: ResponseCode) -> Result<()> {
        let socket = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let addr = socket.local_addr().unwrap();

        tokio::spawn(async move {
            let mut buf = [0u8; 1500];
            let (len, from) = socket.recv_from(&mut buf).await.unwrap();
            let request = Message::from_vec(&buf[..len]).unwrap();

            let mut response = Message::response(request.metadata.id, request.metadata.op_code);
            response.add_query(request.queries[0].clone());
            response.metadata.response_code = code;

            socket
                .send_to(&response.to_vec().unwrap(), from)
                .await
                .unwrap();
        });

        Resolver {
            servers: vec![addr],
        }
        .lookup(
            "example.com.".parse().unwrap(),
            RecordType::SRV,
            &mut StdRng::seed_from_u64(0),
        )
        .await
    }
}
