pub mod attr {
    pub use otel_attributes::*;

    /// The transport a DNS query was received / forwarded on.
    pub fn network_transport(transport: crate::dns::Transport) -> KeyValue {
        const KEY: &str = "network.transport";

        match transport {
            crate::dns::Transport::Udp => KeyValue::new(KEY, "udp"),
            crate::dns::Transport::Tcp => KeyValue::new(KEY, "tcp"),
        }
    }

    /// The DNS query type (e.g. `A`, `AAAA`).
    ///
    /// Only IANA-assigned record types (which `domain` renders by their mnemonic) are
    /// emitted as-is. Unrecognised types are rendered by `domain` as `TYPE<n>` and are
    /// collapsed into `other` so that an (untrusted) peer cannot inflate the metric's
    /// cardinality with exotic query types.
    pub fn dns_question_type(qtype: dns_types::RecordType) -> KeyValue {
        const KEY: &str = "dns.question.type";

        let mnemonic = qtype.to_string();

        if mnemonic.starts_with("TYPE") {
            KeyValue::new(KEY, "other")
        } else {
            KeyValue::new(KEY, mnemonic)
        }
    }

    /// A DNS query that was recursed locally, i.e. forwarded directly to an upstream resolver.
    pub fn dns_recursion_local() -> KeyValue {
        KeyValue::new("dns.recursion", "local")
    }

    /// A DNS query that was recursed through the tunnel, i.e. forwarded to an upstream resolver that is a Resource.
    pub fn dns_recursion_tunnel() -> KeyValue {
        KeyValue::new("dns.recursion", "tunnel")
    }

    /// A DNS query that was recursed in a Site, i.e. resolved by a Gateway itself.
    pub fn dns_recursion_site() -> KeyValue {
        KeyValue::new("dns.recursion", "site")
    }

    /// The response code of a completed DNS lookup (e.g. `NOERROR`, `NXDOMAIN`).
    ///
    /// `domain` renders unassigned codes as `RCODE<n>`; those are collapsed into
    /// `other` so that an (untrusted) upstream cannot inflate the metric's cardinality.
    pub fn dns_response_code(code: dns_types::ResponseCode) -> KeyValue {
        const KEY: &str = "dns.response.code";

        let mnemonic = code.to_string();

        if mnemonic.starts_with("RCODE") {
            KeyValue::new(KEY, "other")
        } else {
            KeyValue::new(KEY, mnemonic)
        }
    }

    /// The upstream resolver of a recursive DNS lookup: the host of a known DoH provider or `_OTHER`.
    ///
    /// Do53 upstreams are arbitrary IPs and therefore all map to `_OTHER`.
    pub fn server_address_dns_upstream(upstream: &crate::dns::Upstream) -> KeyValue {
        const KEY: &str = "server.address";

        match upstream {
            crate::dns::Upstream::DoH { server } => match server.host() {
                std::borrow::Cow::Borrowed(host) => KeyValue::new(KEY, host),
                std::borrow::Cow::Owned(_) => KeyValue::new(KEY, "_OTHER"),
            },
            crate::dns::Upstream::Do53 { .. } => KeyValue::new(KEY, "_OTHER"),
        }
    }

    /// The reason a recursive DNS lookup failed.
    ///
    /// A non-200 response from a DoH upstream becomes `http.<status>` for statuses we expect
    /// from a resolver and `_OTHER` for the rest, so that an (untrusted) upstream cannot
    /// inflate the metric's cardinality.
    pub fn dns_lookup_error_type(error: &anyhow::Error) -> KeyValue {
        let Some(status) = error.chain().find_map(|e| match e.downcast_ref() {
            Some(dns_types::Error::HttpNotSuccess(status, _)) => Some(status.as_u16()),
            _ => None,
        }) else {
            return first_io_error_as_error_type(error);
        };

        match status {
            400 | 401 | 403 | 404 | 405 | 408 | 413 | 414 | 415 | 429 | 500 | 502 | 503 | 504 => {
                error_type(format!("http.{status}"))
            }
            _ => error_type("_OTHER"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::attr::{dns_lookup_error_type, dns_question_type};
    use dns_types::RecordType;
    use opentelemetry::KeyValue;

    #[test]
    fn well_known_question_types_are_emitted_verbatim() {
        assert_eq!(
            dns_question_type(RecordType::A),
            KeyValue::new("dns.question.type", "A")
        );
        assert_eq!(
            dns_question_type(RecordType::AAAA),
            KeyValue::new("dns.question.type", "AAAA")
        );
    }

    #[test]
    fn unknown_question_types_collapse_to_other() {
        assert_eq!(
            dns_question_type(RecordType::from_int(60000)),
            KeyValue::new("dns.question.type", "other")
        );
    }

    #[test]
    fn http_errors_map_to_bounded_status() {
        let http_error = |status| {
            anyhow::Error::new(dns_types::Error::HttpNotSuccess(
                http::StatusCode::from_u16(status).unwrap(),
                String::new(),
            ))
        };

        assert_eq!(
            dns_lookup_error_type(&http_error(403)),
            KeyValue::new("error.type", "http.403")
        );
        assert_eq!(
            dns_lookup_error_type(&http_error(418)),
            KeyValue::new("error.type", "_OTHER")
        );
    }
}
