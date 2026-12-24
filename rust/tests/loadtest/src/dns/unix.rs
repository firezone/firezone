use anyhow::{Context as _, Result, ensure};
use hickory_resolver::TokioResolver;
use hickory_resolver::config::{NameServerConfig, ResolveHosts, ResolverConfig};
use hickory_resolver::net::runtime::TokioRuntimeProvider;
use hickory_resolver::net::{DnsError, NetError};
use hickory_resolver::proto::op::ResponseCode;
use hickory_resolver::proto::rr::{Name, RecordType};
use hickory_resolver::system_conf::read_system_conf;
use rand::rngs::StdRng;
use rand::seq::IndexedRandom as _;
use std::net::IpAddr;

/// Queries the system's DNS servers.
///
/// Each server has its own resolver because a single one would hide a broken server by falling back to the others.
#[derive(Clone)]
pub struct Resolver {
    servers: Vec<(IpAddr, TokioResolver)>,
}

impl Resolver {
    pub fn from_system() -> Result<Self> {
        let (config, _) = read_system_conf().context("Failed to read system DNS config")?;

        Self::new(config.name_servers().to_vec())
    }

    fn new(servers: Vec<NameServerConfig>) -> Result<Self> {
        ensure!(!servers.is_empty(), "No DNS servers configured");

        let servers = servers
            .into_iter()
            .map(|server| {
                let ip = server.ip;
                let mut builder = TokioResolver::builder_with_config(
                    ResolverConfig::from_parts(None, vec![], vec![server]),
                    TokioRuntimeProvider::default(),
                );

                let options = builder.options_mut();
                options.cache_size = 0;
                options.use_hosts_file = ResolveHosts::Never;
                options.attempts = 0; // A retry would hide a lost response.

                let resolver = builder.build().context("Failed to build DNS resolver")?;

                Ok((ip, resolver))
            })
            .collect::<Result<_>>()?;

        Ok(Self { servers })
    }

    /// Sends a query to a random server.
    pub async fn lookup(
        &self,
        domain: Name,
        record_type: RecordType,
        rng: &mut StdRng,
    ) -> Result<()> {
        let (server, resolver) = self
            .servers
            .choose(rng)
            .expect("should have at least one server");

        match resolver.lookup(domain, record_type).await {
            Ok(_) => Ok(()),
            Err(NetError::Dns(DnsError::NoRecordsFound(no_records)))
                if matches!(
                    no_records.response_code,
                    ResponseCode::NoError | ResponseCode::NXDomain
                ) =>
            {
                Ok(())
            }
            Err(e) => Err(e).with_context(|| format!("Query to {server} failed")),
        }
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

        let mut server = NameServerConfig::udp_and_tcp(addr.ip());
        for connection in &mut server.connections {
            connection.port = addr.port();
        }

        Resolver::new(vec![server])
            .unwrap()
            .lookup(
                "example.com.".parse().unwrap(),
                RecordType::SRV,
                &mut StdRng::seed_from_u64(0),
            )
            .await
    }
}
