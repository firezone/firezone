use std::{
    collections::{HashMap, VecDeque, hash_map::Entry},
    ops::ControlFlow,
    time::Duration,
};

use anyhow::Result;
use connlib_model::{GatewayId, ResourceId};
use dns_types::DomainName;
use fast_random_state::FastRandomState;
use ip_packet::IpPacket;
use jiff::Timestamp;

use crate::{
    dns::resource_stub_resolver::{DnsResourceDomain, DnsResourceDomainId},
    p2p_control::{self, dns_resource_nat::ProxyIps},
    unique_packet_buffer::UniquePacketBuffer,
};

/// Tracks the domains for which we have set up a NAT per gateway.
///
/// The IPs for DNS resources get assigned on the client.
/// In order to route them to the actual resource, the gateway needs to set up a NAT table.
/// Until the NAT is set up, packets sent to these resources are effectively black-holed.
#[derive(Default)]
pub struct DnsResourceNat {
    inner: HashMap<
        (GatewayId, DnsResourceDomainId, ResourceId),
        (DnsResourceDomain, State, IpPacket),
        FastRandomState,
    >,

    assigned_ips_packets: VecDeque<(GatewayId, DnsResourceDomain, ResourceId, IpPacket)>,
}

impl DnsResourceNat {
    /// Updates the DNS resource NAT state for a domain, buffering the given packets until the
    /// NAT is set up.
    ///
    /// Returns the packets that can be sent right away because the NAT is already confirmed.
    pub fn update(
        &mut self,
        domain: DnsResourceDomain,
        gid: GatewayId,
        rid: ResourceId,
        proxy_ips: ProxyIps,
        packets_for_domain: VecDeque<IpPacket>,
        now: Timestamp,
    ) -> Result<VecDeque<IpPacket>> {
        match self.inner.entry((gid, domain.id(), rid)) {
            Entry::Vacant(v) => {
                tracing::trace!(%domain, %gid, %rid, "No DNS resource NAT state, creating `Pending` entry");

                let mut buffered_packets =
                    UniquePacketBuffer::with_capacity_power_of_2(5, "dns-resource-nat-initial"); // 2^5 = 32
                buffered_packets.extend(packets_for_domain);

                let assigned_ips = p2p_control::dns_resource_nat::assigned_ips(
                    rid,
                    domain.name().clone(),
                    proxy_ips,
                )?;

                v.insert((
                    domain.clone(),
                    State::Pending {
                        sent_at: now,
                        buffered_packets,

                        should_buffer: true,
                    },
                    assigned_ips.clone(),
                ));

                self.assigned_ips_packets
                    .push_back((gid, domain, rid, assigned_ips));
            }
            Entry::Occupied(mut o) => {
                let (_, state, assigned_ips) = o.get_mut();

                match state {
                    State::Confirmed => {
                        tracing::trace!(%domain, %gid, %rid, "DNS resource NAT already confirmed");

                        return Ok(packets_for_domain);
                    }
                    State::Failed => {
                        tracing::trace!(%domain, %gid, %rid, "DNS resource NAT failed");

                        // Same as `handle_outgoing`: some of these might be black-holed on
                        // the Gateway but there isn't much we can do.
                        return Ok(packets_for_domain);
                    }
                    State::Evicted if packets_for_domain.is_empty() => {
                        tracing::trace!(%domain, %gid, %rid, "DNS resource NAT evicted");

                        return Ok(packets_for_domain);
                    }
                    State::Evicted => {
                        tracing::debug!(%domain, %gid, %rid, "Setting up evicted DNS resource NAT again");

                        let mut buffered_packets = UniquePacketBuffer::with_capacity_power_of_2(
                            5, // 2^5 = 32
                            "dns-resource-nat-evicted",
                        );
                        buffered_packets.extend(packets_for_domain);

                        *state = State::Pending {
                            sent_at: now,
                            buffered_packets,
                            should_buffer: true,
                        };

                        self.assigned_ips_packets.push_back((
                            gid,
                            domain,
                            rid,
                            assigned_ips.clone(),
                        ));
                    }
                    State::Recreating { should_buffer } => {
                        tracing::trace!(%domain, %gid, %rid, "Recreating DNS resource NAT");

                        let mut buffered_packets = UniquePacketBuffer::with_capacity_power_of_2(
                            5, // 2^5 = 32
                            "dns-resource-nat-recreating",
                        );
                        buffered_packets.extend(packets_for_domain);

                        *state = State::Pending {
                            sent_at: now,
                            buffered_packets,
                            should_buffer: *should_buffer,
                        };

                        self.assigned_ips_packets.push_back((
                            gid,
                            domain,
                            rid,
                            assigned_ips.clone(),
                        ));
                    }
                    State::Pending {
                        sent_at,
                        buffered_packets,
                        ..
                    } => {
                        tracing::trace!(%domain, %gid, %rid, "Pending DNS resource NAT setup");

                        buffered_packets.extend(packets_for_domain);

                        if should_send_assigned_ips_packet(now, *sent_at) {
                            *sent_at = now;
                            self.assigned_ips_packets.push_back((
                                gid,
                                domain,
                                rid,
                                assigned_ips.clone(),
                            ));
                        }
                    }
                }
            }
        }

        Ok(VecDeque::default())
    }

    /// Recreate the DNS resource NAT state for a given domain.
    ///
    /// This will trigger the client to submit another `AssignedIp`s event to the Gateway.
    /// On the Gateway, such an event causes a new DNS resolution.
    ///
    /// We call this function every time a client issues a DNS query for a certain domain.
    /// Coupling this behaviour together allows a client to refresh the DNS resolution of a DNS resource on the Gateway
    /// through local DNS resolutions.
    ///
    /// We model the [`State::Recreating`] state differently from just removing the entry to allow packets
    /// to continue flowing to the Gateway while the DNS resource NAT is being recreated.
    /// In most cases, the DNS records will not change and as such, performing this will not interrupt the flow of packets.
    pub fn recreate(&mut self, domain: DomainName) {
        for (_, state, _) in self
            .inner
            .values_mut()
            .filter(|(candidate, _, _)| candidate.name() == &domain)
        {
            let should_buffer = match state {
                State::Recreating { .. } | State::Pending { .. } => continue,
                State::Confirmed => false, // Don't buffer packets if already confirmed.
                State::Failed | State::Evicted => true, // No NAT, buffer packets until confirmed.
            };

            tracing::debug!(%domain, "Re-creating DNS resource NAT");
            *state = State::Recreating { should_buffer };
        }
    }

    /// Handles an outgoing packet for a DNS resource.
    ///
    /// Continues with the packet if it should be sent now. If the DNS resource NAT is still being
    /// created, the packet gets buffered instead.
    pub fn handle_outgoing(
        &mut self,
        gid: GatewayId,
        domain: &DnsResourceDomain,
        rid: ResourceId,
        packet: IpPacket,
        now: Timestamp,
    ) -> ControlFlow<(), IpPacket> {
        let Some((_, state, assigned_ips)) = self.inner.get_mut(&(gid, domain.id(), rid)) else {
            tracing::debug!(%gid, %domain, %rid, "No DNS resource NAT entry");

            return ControlFlow::Continue(packet); // Pass-through packet.
        };

        match state {
            State::Pending {
                should_buffer: true,
                buffered_packets,
                sent_at,
            } => {
                buffered_packets.push(packet);

                if should_send_assigned_ips_packet(now, *sent_at) {
                    *sent_at = now;
                    self.assigned_ips_packets.push_back((
                        gid,
                        domain.clone(),
                        rid,
                        assigned_ips.clone(),
                    ));
                }

                ControlFlow::Break(())
            }
            State::Pending {
                should_buffer: false,
                sent_at,
                ..
            } => {
                if should_send_assigned_ips_packet(now, *sent_at) {
                    *sent_at = now;
                    self.assigned_ips_packets.push_back((
                        gid,
                        domain.clone(),
                        rid,
                        assigned_ips.clone(),
                    ));
                }

                ControlFlow::Continue(packet)
            }
            State::Evicted => {
                tracing::debug!(%gid, %domain, %rid, "Setting up evicted DNS resource NAT again");

                let mut buffered_packets = UniquePacketBuffer::with_capacity_power_of_2(
                    5, // 2^5 = 32
                    "dns-resource-nat-evicted",
                );
                buffered_packets.push(packet);

                *state = State::Pending {
                    sent_at: now,
                    buffered_packets,
                    should_buffer: true,
                };
                self.assigned_ips_packets.push_back((
                    gid,
                    domain.clone(),
                    rid,
                    assigned_ips.clone(),
                ));

                ControlFlow::Break(())
            }
            State::Recreating { .. } | State::Confirmed | State::Failed => {
                // Some of these might be black-holed on the Gateway (i.e. in `Failed`).
                // But there isn't much we can do ...
                ControlFlow::Continue(packet)
            }
        }
    }

    pub fn clear_by_gateway(&mut self, gid: &GatewayId) {
        for _ in self
            .inner
            .extract_if(|(candidate, _, _), _| candidate == gid)
        {}
    }

    pub fn clear_by_resource(&mut self, rid: &ResourceId) {
        for _ in self
            .inner
            .extract_if(|(_, _, candidate), _| candidate == rid)
        {}
    }

    pub(crate) fn on_domain_status(
        &mut self,
        gid: GatewayId,
        domain: DnsResourceDomain,
        res: p2p_control::dns_resource_nat::DomainStatus,
    ) -> impl IntoIterator<Item = IpPacket> {
        let Entry::Occupied(mut nat_entry) = self.inner.entry((gid, domain.id(), res.resource))
        else {
            tracing::debug!(%gid, domain = %res.domain, "No DNS resource NAT state, ignoring response");
            return into_iter(None);
        };

        let (_, nat_state, _) = nat_entry.get_mut();

        if res.status == p2p_control::dns_resource_nat::NatStatus::Evicted {
            // A `Pending` NAT gets set up again by the `AssignedIps` we already sent.
            if !matches!(nat_state, State::Pending { .. }) {
                tracing::debug!(%gid, domain = %res.domain, "DNS resource NAT got evicted");
                *nat_state = State::Evicted;
            }

            return into_iter(None);
        }

        if res.status != p2p_control::dns_resource_nat::NatStatus::Active {
            tracing::debug!(%gid, domain = %res.domain, "DNS resource NAT is not active");
            nat_state.failed();
            return into_iter(None);
        }

        tracing::debug!(%gid, domain = %res.domain, num_buffered_packets = %nat_state.num_buffered_packets(), "DNS resource NAT is active");

        into_iter(Some(nat_state.confirm()))
    }

    pub fn poll_packet(&mut self) -> Option<(GatewayId, DnsResourceDomain, ResourceId, IpPacket)> {
        self.assigned_ips_packets.pop_front()
    }
}

fn should_send_assigned_ips_packet(now: Timestamp, sent_at: Timestamp) -> bool {
    Duration::try_from(now.duration_since(sent_at)).unwrap_or_default() >= Duration::from_secs(2)
}

fn into_iter<T>(option: Option<T>) -> impl IntoIterator<Item = IpPacket>
where
    T: IntoIterator<Item = IpPacket>,
{
    option.into_iter().flatten()
}

enum State {
    Pending {
        sent_at: Timestamp,
        buffered_packets: UniquePacketBuffer,

        should_buffer: bool,
    },
    Recreating {
        should_buffer: bool,
    },
    Confirmed,
    Failed,
    /// The Gateway removed the NAT; we set it up again with the next packet for it.
    Evicted,
}

impl State {
    fn num_buffered_packets(&self) -> usize {
        match self {
            State::Pending {
                buffered_packets, ..
            } => buffered_packets.len(),
            State::Confirmed => 0,
            State::Recreating { .. } => 0,
            State::Failed => 0,
            State::Evicted => 0,
        }
    }

    fn confirm(&mut self) -> impl Iterator<Item = IpPacket> + use<> {
        let buffered_packets = match std::mem::replace(self, State::Confirmed) {
            State::Pending {
                buffered_packets, ..
            } => Some(buffered_packets.into_iter()),
            State::Recreating { .. } => None,
            State::Confirmed => None,
            State::Failed => None,
            State::Evicted => None,
        };

        buffered_packets.into_iter().flatten()
    }

    fn failed(&mut self) {
        *self = State::Failed;
    }
}

#[cfg(test)]
mod tests {
    use std::net::Ipv4Addr;

    use crate::p2p_control::dns_resource_nat::NatStatus;

    use dns_types::DomainNameRef;
    use dns_types::prelude::*;

    use super::*;

    #[test]
    fn no_recreate_nat_for_failed_response() {
        let mut dns_resource_nat = DnsResourceNat::default();

        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();
        assert!(dns_resource_nat.poll_packet().is_some());

        dns_resource_nat.on_domain_status(
            GID,
            example_com(),
            p2p_control::dns_resource_nat::DomainStatus {
                status: p2p_control::dns_resource_nat::NatStatus::Inactive,
                resource: RID,
                domain: EXAMPLE_COM.to_vec(),
            },
        );

        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();
        assert!(dns_resource_nat.poll_packet().is_none());
    }

    #[test]
    fn recreate_failed_nat() {
        let mut dns_resource_nat = DnsResourceNat::default();

        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();
        dns_resource_nat.on_domain_status(
            GID,
            example_com(),
            p2p_control::dns_resource_nat::DomainStatus {
                status: p2p_control::dns_resource_nat::NatStatus::Inactive,
                resource: RID,
                domain: EXAMPLE_COM.to_vec(),
            },
        );

        dns_resource_nat.recreate(EXAMPLE_COM.to_vec());

        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();
        assert!(dns_resource_nat.poll_packet().is_some());

        // Should buffer packets if we are coming from `Failed`.
        let packet =
            ip_packet::make::udp_packet(Ipv4Addr::LOCALHOST, Ipv4Addr::LOCALHOST, 0, 0, &[])
                .unwrap();

        let control_flow = dns_resource_nat.handle_outgoing(
            GID,
            &example_com(),
            RID,
            packet,
            Timestamp::constant(1_700_000_000, 0),
        );

        assert!(control_flow.is_break());
    }

    #[test]
    fn buffer_packets_until_nat_is_active() {
        let mut dns_resource_nat = DnsResourceNat::default();

        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();

        let packet =
            ip_packet::make::udp_packet(Ipv4Addr::LOCALHOST, Ipv4Addr::LOCALHOST, 0, 0, &[])
                .unwrap();

        let control_flow = dns_resource_nat.handle_outgoing(
            GID,
            &example_com(),
            RID,
            packet.clone(),
            Timestamp::constant(1_700_000_000, 0),
        );

        assert!(control_flow.is_break());

        let packets = dns_resource_nat.on_domain_status(
            GID,
            example_com(),
            p2p_control::dns_resource_nat::DomainStatus {
                status: p2p_control::dns_resource_nat::NatStatus::Active,
                resource: RID,
                domain: EXAMPLE_COM.to_vec(),
            },
        );

        assert_eq!(packets.into_iter().collect::<Vec<_>>(), vec![packet]);
    }

    #[test]
    fn dont_buffer_packets_upon_recreate() {
        let mut dns_resource_nat = DnsResourceNat::default();

        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();
        dns_resource_nat.on_domain_status(
            GID,
            example_com(),
            p2p_control::dns_resource_nat::DomainStatus {
                status: p2p_control::dns_resource_nat::NatStatus::Active,
                resource: RID,
                domain: EXAMPLE_COM.to_vec(),
            },
        );

        dns_resource_nat.recreate(EXAMPLE_COM.to_vec());
        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();

        let app_packet =
            ip_packet::make::udp_packet(Ipv4Addr::LOCALHOST, Ipv4Addr::LOCALHOST, 0, 0, &[])
                .unwrap();

        let control_flow = dns_resource_nat.handle_outgoing(
            GID,
            &example_com(),
            RID,
            app_packet,
            Timestamp::constant(1_700_000_000, 0),
        );

        assert!(control_flow.is_continue());
        assert!(dns_resource_nat.poll_packet().is_some());
    }

    #[test]
    fn forwards_buffered_packets_when_nat_already_confirmed() {
        let mut dns_resource_nat = DnsResourceNat::default();

        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();
        dns_resource_nat.on_domain_status(
            GID,
            example_com(),
            p2p_control::dns_resource_nat::DomainStatus {
                status: p2p_control::dns_resource_nat::NatStatus::Active,
                resource: RID,
                domain: EXAMPLE_COM.to_vec(),
            },
        );

        let packet =
            ip_packet::make::udp_packet(Ipv4Addr::LOCALHOST, Ipv4Addr::LOCALHOST, 0, 0, &[])
                .unwrap();

        let packets = dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::from([packet.clone()]),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();

        assert_eq!(packets, VecDeque::from([packet]));
    }

    #[test]
    fn resend_intent_after_2_seconds() {
        let mut dns_resource_nat = DnsResourceNat::default();
        let mut now = Timestamp::constant(1_700_000_000, 0);

        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                now,
            )
            .unwrap();
        assert!(dns_resource_nat.poll_packet().is_some());

        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                now,
            )
            .unwrap();
        assert!(dns_resource_nat.poll_packet().is_none());

        now += Duration::from_secs(2);

        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                now,
            )
            .unwrap();
        assert!(dns_resource_nat.poll_packet().is_some());
    }

    #[test]
    fn resend_intent_on_outgoing_packet_after_2s() {
        let mut dns_resource_nat = DnsResourceNat::default();
        let mut now = Timestamp::constant(1_700_000_000, 0);

        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                now,
            )
            .unwrap();
        assert!(dns_resource_nat.poll_packet().is_some());

        now += Duration::from_secs(2);

        let app_packet =
            ip_packet::make::udp_packet(Ipv4Addr::LOCALHOST, Ipv4Addr::LOCALHOST, 0, 0, &[])
                .unwrap();

        let control_flow =
            dns_resource_nat.handle_outgoing(GID, &example_com(), RID, app_packet, now);

        assert!(control_flow.is_break());
        assert!(dns_resource_nat.poll_packet().is_some());
    }

    #[test]
    fn create_nat_for_two_resources_sharing_domain() {
        let mut dns_resource_nat = DnsResourceNat::default();

        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();
        assert!(dns_resource_nat.poll_packet().is_some());

        dns_resource_nat.on_domain_status(
            GID,
            example_com(),
            p2p_control::dns_resource_nat::DomainStatus {
                status: p2p_control::dns_resource_nat::NatStatus::Active,
                resource: RID,
                domain: EXAMPLE_COM.to_vec(),
            },
        );

        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID2,
                ProxyIps::for_test(),
                VecDeque::default(),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();
        assert!(dns_resource_nat.poll_packet().is_some());
    }

    #[test]
    fn evicted_nat_is_set_up_again_with_next_packets() {
        let mut dns_resource_nat = confirmed_nat();
        dns_resource_nat.on_domain_status(GID, example_com(), domain_status(NatStatus::Evicted));

        let packet1 = app_packet(1);
        let sendable = dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::from([packet1.clone()]),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();
        assert!(sendable.is_empty());
        assert!(dns_resource_nat.poll_packet().is_some());

        let packet2 = app_packet(2);
        let control_flow = dns_resource_nat.handle_outgoing(
            GID,
            &example_com(),
            RID,
            packet2.clone(),
            Timestamp::constant(1_700_000_000, 0),
        );
        assert!(control_flow.is_break());

        let buffered_packets = dns_resource_nat
            .on_domain_status(GID, example_com(), domain_status(NatStatus::Active))
            .into_iter()
            .collect::<Vec<_>>();
        assert_eq!(buffered_packets, vec![packet1, packet2]);
    }

    #[test]
    fn evicted_nat_is_set_up_again_with_dns_query() {
        let mut dns_resource_nat = confirmed_nat();
        dns_resource_nat.on_domain_status(GID, example_com(), domain_status(NatStatus::Evicted));

        dns_resource_nat.recreate(example_com().name().clone());
        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();
        assert!(dns_resource_nat.poll_packet().is_some());

        let control_flow = dns_resource_nat.handle_outgoing(
            GID,
            &example_com(),
            RID,
            app_packet(1),
            Timestamp::constant(1_700_000_000, 0),
        );
        assert!(control_flow.is_break());
    }

    #[test]
    fn evicted_status_does_not_interrupt_pending_nat() {
        let mut dns_resource_nat = DnsResourceNat::default();
        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();
        let packet = app_packet(1);
        let control_flow = dns_resource_nat.handle_outgoing(
            GID,
            &example_com(),
            RID,
            packet.clone(),
            Timestamp::constant(1_700_000_000, 0),
        );
        assert!(control_flow.is_break());

        dns_resource_nat.on_domain_status(GID, example_com(), domain_status(NatStatus::Evicted));

        let buffered_packets = dns_resource_nat
            .on_domain_status(GID, example_com(), domain_status(NatStatus::Active))
            .into_iter()
            .collect::<Vec<_>>();
        assert_eq!(buffered_packets, vec![packet]);
    }

    fn confirmed_nat() -> DnsResourceNat {
        let mut dns_resource_nat = DnsResourceNat::default();
        dns_resource_nat
            .update(
                example_com(),
                GID,
                RID,
                ProxyIps::for_test(),
                VecDeque::default(),
                Timestamp::constant(1_700_000_000, 0),
            )
            .unwrap();
        dns_resource_nat.on_domain_status(GID, example_com(), domain_status(NatStatus::Active));
        while dns_resource_nat.poll_packet().is_some() {}

        dns_resource_nat
    }

    fn domain_status(status: NatStatus) -> p2p_control::dns_resource_nat::DomainStatus {
        p2p_control::dns_resource_nat::DomainStatus {
            status,
            resource: RID,
            domain: EXAMPLE_COM.to_vec(),
        }
    }

    fn app_packet(src_port: u16) -> IpPacket {
        ip_packet::make::udp_packet(Ipv4Addr::LOCALHOST, Ipv4Addr::LOCALHOST, src_port, 0, &[])
            .unwrap()
    }

    const EXAMPLE_COM: DomainNameRef =
        unsafe { DomainNameRef::from_octets_unchecked(b"\x08example\x03com\x00") };
    const GID: GatewayId = GatewayId::from_u128(1);
    const RID: ResourceId = ResourceId::from_u128(2);
    const RID2: ResourceId = ResourceId::from_u128(3);
    fn example_com() -> DnsResourceDomain {
        DnsResourceDomain::for_test(0, EXAMPLE_COM.to_vec())
    }
}
