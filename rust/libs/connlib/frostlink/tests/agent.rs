//! Scenario coverage for the frostlink path model.
//!
//! Layout follows the model's life-cycle: bootstrap via handshake fan-out,
//! session establishment, probing and (promote-only) selection, and failure
//! handling (WireGuard distress, new candidates, roam). Flow-level coverage
//! lives in the tunnel proptest.

#![allow(clippy::unwrap_used)]

use jiff::Timestamp;
use std::net::{IpAddr, SocketAddr};
use std::time::Duration;

use frostlink::{
    Agent, Candidate, CandidateKind, Event, PROBE_BUDGET, PROBE_BURST_GAPS, PROBE_DST, PROBE_SRC,
    Payload, Probe, REKEY_DISTRESS_ATTEMPTS, RESPONDER_DEDUP_TTL, Transmit,
};
use ip_packet::{Icmpv6Type, IpPacket};
use zeroize::Zeroizing;

// --- bootstrap: handshake fan-out ---

#[test]
fn outbound_handshake_init_fans_out_on_every_relay_pair() {
    let mut a = agent_with_relay_pairs();
    let init = handshake_init_bytes();
    a.send_handshake_initiation(init.clone(), Timestamp::UNIX_EPOCH);
    a.handle_timeout(Timestamp::UNIX_EPOCH);

    let transmits = a.transmits();
    assert_eq!(transmits.len(), 3, "one per relay-involving pair");
    let payload = Payload::HandshakeInitiation(init);
    for t in &transmits {
        assert_eq!(t.payload, payload);
    }
}

#[test]
fn outbound_handshake_init_arms_retransmits_with_initial_50ms_deadline() {
    let mut a = agent_with_relay_pairs();
    a.send_handshake_initiation(handshake_init_bytes(), Timestamp::UNIX_EPOCH);
    a.handle_timeout(Timestamp::UNIX_EPOCH);
    let _ = a.transmits();
    let next = a.poll_timeout().expect("retransmit deadline");
    assert_eq!(next, Timestamp::UNIX_EPOCH + ms(50));
}

#[test]
fn retransmit_ladder_runs_once_then_stops() {
    let mut a = agent_with_relay_pairs();

    a.send_handshake_initiation(handshake_init_bytes(), Timestamp::UNIX_EPOCH);
    a.handle_timeout(Timestamp::UNIX_EPOCH);
    let _ = a.transmits();

    // Gaps after the first 50ms fire. The ladder ends at 1600ms and stops —
    // WireGuard's own re-init drives retransmission after that, so it does not
    // repeat the tail.
    let mut t = Timestamp::UNIX_EPOCH + ms(50);
    let gaps: [u64; 7] = [50, 50, 100, 200, 400, 800, 1600];
    for &gap in &gaps {
        a.handle_timeout(t);
        let _ = a.transmits();
        let next = a.poll_timeout().expect("deadline");
        assert_eq!(next, t + ms(gap));
        t = next;
    }

    // The final step fires; the one-time ladder is Timestamp::UNIX_EPOCH spent.
    a.handle_timeout(t);
    let _ = a.transmits();
    assert_eq!(
        a.poll_timeout(),
        None,
        "the ladder does not repeat its tail"
    );
}

#[test]
fn a_wireguard_reinit_refans_once_without_re_arming_the_ladder() {
    let mut a = agent_with_relay_pairs();

    // First init arms the one-time fast ladder on each relay pair.
    a.send_handshake_initiation(handshake_init_bytes(), Timestamp::UNIX_EPOCH);
    a.handle_timeout(Timestamp::UNIX_EPOCH);
    let _ = a.transmits();

    // Drain the fast head to exhaustion.
    let mut t = Timestamp::UNIX_EPOCH + ms(50);
    while let Some(next) = a.poll_timeout() {
        t = next;
        a.handle_timeout(t);
        let _ = a.transmits();
    }

    // A WireGuard re-init (fresh bytes, still no session) re-fans to every relay
    // pair once but does not restart the fast ladder.
    let reinit = Handshake::new_seeded(t, 1).init;
    a.send_handshake_initiation(reinit.clone(), t + secs(2));
    a.handle_timeout(t + secs(2));

    let transmits = a.transmits();
    assert_eq!(
        transmits.len(),
        3,
        "the re-init fans out once per relay pair"
    );
    for tr in &transmits {
        assert_eq!(tr.payload, Payload::HandshakeInitiation(reinit.clone()));
    }
    assert_eq!(
        a.poll_timeout(),
        None,
        "the re-init does not re-arm the fast ladder",
    );
}

#[test]
fn inbound_handshake_response_stops_the_fanout() {
    let mut a = agent_with_relay_pairs();

    a.send_handshake_initiation(handshake_init_bytes(), Timestamp::UNIX_EPOCH);
    a.handle_timeout(Timestamp::UNIX_EPOCH);
    let _ = a.transmits();

    let mut hs = Handshake::new(Timestamp::UNIX_EPOCH).with_response(Timestamp::UNIX_EPOCH);
    let _ = a.receive(
        &mut hs.initiator,
        &mut hs.initiator_interface,
        &hs.response,
        (addr(2), addr(4)),
        Timestamp::UNIX_EPOCH,
    );
    a.drain_events();
    let _ = a.transmits();

    // Established: no more init retransmits, only probes Timestamp::UNIX_EPOCH.
    let later = a.advance(Timestamp::UNIX_EPOCH, Timestamp::UNIX_EPOCH + secs(3));
    assert!(
        later
            .transmits
            .iter()
            .all(|(_, t)| matches!(t.payload, Payload::ProbeRequest(_) | Payload::ProbeReply(_))),
        "after establishment nothing re-handshakes; only probes go out",
    );
}

#[test]
fn an_inbound_init_keeps_the_fanout_until_the_session_is_confirmed() {
    let mut a = agent_with_relay_pairs();
    let init = handshake_init_bytes();
    a.send_handshake_initiation(init.clone(), Timestamp::UNIX_EPOCH);

    // The peer's init lands before ours went out, e.g. a stale re-key from a
    // connection the peer has since replaced and no longer knows the session of.
    let mut hs = Handshake::new(Timestamp::UNIX_EPOCH);
    let _ = a.receive(
        &mut hs.responder,
        &mut hs.responder_interface,
        &hs.init,
        (addr(2), addr(4)),
        Timestamp::UNIX_EPOCH,
    );
    a.drain_events();
    let _ = a.transmits();

    let fanout = a.tick(Timestamp::UNIX_EPOCH);
    let init = Payload::HandshakeInitiation(init);
    assert_eq!(
        fanout.iter().filter(|t| t.payload == init).count(),
        3,
        "our own init still reaches every relay pair",
    );

    a.confirm_session(Timestamp::UNIX_EPOCH + ms(10));
    let later = a.advance(
        Timestamp::UNIX_EPOCH + ms(10),
        Timestamp::UNIX_EPOCH + secs(3),
    );
    assert!(
        later.transmits.iter().all(|(_, t)| t.payload != init),
        "a confirmed session ends the fan-out",
    );
}

#[test]
fn rejected_handshake_leaves_state_untouched() {
    let mut a = agent_with_relay_pairs();
    let mut hs = Handshake::new(Timestamp::UNIX_EPOCH);

    let _ = a.receive(
        &mut reject_all(),
        &mut hs.responder_interface,
        &hs.init,
        (addr(2), addr(4)),
        Timestamp::UNIX_EPOCH,
    );

    assert!(a.poll_event().is_none());
    assert!(a.poll_transmit().is_none());
    assert_eq!(a.primary(), None);
}

#[test]
fn responder_dedup_replays_within_window_then_expires() {
    let mut a = agent_with_relay_pairs();
    let mut hs = Handshake::new(Timestamp::UNIX_EPOCH);
    let path = (addr(2), addr(4));

    assert!(
        a.receive(
            &mut hs.responder,
            &mut hs.responder_interface,
            &hs.init,
            path,
            Timestamp::UNIX_EPOCH
        )
        .is_ok()
    );
    a.drain_events();
    let _ = a.transmits();

    // The tunnel rejects a replay; one inside the window is answered from the cache.
    let replay_at = Timestamp::UNIX_EPOCH + RESPONDER_DEDUP_TTL - ms(1);
    assert!(
        a.receive(
            &mut hs.responder,
            &mut hs.responder_interface,
            &hs.init,
            path,
            replay_at
        )
        .is_ok()
    );
    assert!(a.poll_transmit().is_some(), "cached response replayed");

    a.handle_timeout(Timestamp::UNIX_EPOCH + RESPONDER_DEDUP_TTL);
    let _ = a.transmits();

    let expired_at = Timestamp::UNIX_EPOCH + RESPONDER_DEDUP_TTL + secs(1);
    assert!(matches!(
        a.receive(
            &mut hs.responder,
            &mut hs.responder_interface,
            &hs.init,
            path,
            expired_at
        ),
        Err(sanstun::Error::ReplayedHandshakeInitiation)
    ));
    assert!(a.poll_transmit().is_none(), "cache expired");
}

// --- session establishment and preliminary primary ---

#[test]
fn establishing_init_adopts_its_relay_path_as_the_primary() {
    // The init that establishes the session arrives over the relay fan-out;
    // adopting its path gives the responder a working primary immediately, so
    // its connection carries data before the first probe reply. Probing then
    // promotes away from the relay.
    let mut a = agent_with_relay_pairs();
    let mut hs = Handshake::new(Timestamp::UNIX_EPOCH);

    let _ = a.receive(
        &mut hs.responder,
        &mut hs.responder_interface,
        &hs.init,
        (addr(2), addr(4)),
        Timestamp::UNIX_EPOCH,
    );

    assert_eq!(
        a.primary(),
        Some((addr(2), addr(4))),
        "the establishing init's path becomes the preliminary primary",
    );
    match a.poll_event() {
        Some(Event::PrimaryChanged { local, remote }) => {
            assert_eq!((local, remote), (addr(2), addr(4)));
        }
        other => panic!("expected PrimaryChanged, got {other:?}"),
    }
}

#[test]
fn handshake_response_seeds_preliminary_primary_by_tier() {
    let mut a = agent_with_relay_pairs();

    // A response on the relay pair adopts it (no other primary yet).
    bootstrap_primary(&mut a, (addr(2), addr(4)), Timestamp::UNIX_EPOCH);
    assert_eq!(a.primary(), Some((addr(2), addr(4))));
}

#[test]
fn the_confirming_keepalive_goes_back_on_the_responses_path() {
    let (mut a, t0) = direct_primary_with_relay_fallback();

    let mut hs = Handshake::new_seeded(t0, 1).with_response(t0);
    a.receive(
        &mut hs.initiator,
        &mut hs.initiator_interface,
        &hs.response,
        (addr(2), addr(4)),
        t0 + secs(1),
    )
    .expect("response accepted");

    let keepalives = a
        .transmits()
        .into_iter()
        .filter(|t| matches!(t.payload, Payload::Keepalive(_)))
        .map(|t| (t.local, t.remote))
        .collect::<Vec<_>>();
    assert_eq!(keepalives, vec![(addr(2), addr(4))]);
    assert_eq!(a.primary(), Some((addr(1), addr(3))));
}

// --- probing and promote-only selection ---

#[test]
fn probe_reply_promotes_to_a_better_tier() {
    // Relay preliminary, then a host probe reply promotes (host beats relay).
    let mut a = agent_with_relay_pairs();
    bootstrap_primary(&mut a, (addr(2), addr(4)), Timestamp::UNIX_EPOCH);
    assert_eq!(a.primary(), Some((addr(2), addr(4))));
    a.drain_events();

    let probes = a.tick(Timestamp::UNIX_EPOCH);
    a.ack_probe(&probes, (addr(1), addr(3)), Timestamp::UNIX_EPOCH + ms(30));

    assert_eq!(
        a.primary(),
        Some((addr(1), addr(3))),
        "a host probe reply promotes over the relay preliminary",
    );
}

#[test]
fn a_higher_priority_pair_wins_the_same_tier_when_rtts_are_a_wash_out() {
    let mut a = agent_with_relay_pairs();
    let preferred =
        Candidate::from_sdp_string("candidate:1 1 udp 2130706431 127.0.0.1 5 typ host").unwrap();
    a.add_remote_candidate(preferred, Timestamp::UNIX_EPOCH);
    bootstrap_primary(&mut a, (addr(2), addr(4)), Timestamp::UNIX_EPOCH);

    let probes = a.tick(Timestamp::UNIX_EPOCH);
    a.ack_probe(&probes, (addr(1), addr(3)), Timestamp::UNIX_EPOCH + ms(10));
    a.ack_probe(&probes, (addr(1), addr(5)), Timestamp::UNIX_EPOCH + ms(12));

    assert_eq!(a.primary(), Some((addr(1), addr(5))));
}

#[test]
fn a_clearly_faster_pair_wins_the_same_tier_despite_a_lower_priority() {
    let mut a = agent_with_relay_pairs();
    let preferred =
        Candidate::from_sdp_string("candidate:1 1 udp 2130706431 127.0.0.1 5 typ host").unwrap();
    a.add_remote_candidate(preferred, Timestamp::UNIX_EPOCH);
    bootstrap_primary(&mut a, (addr(2), addr(4)), Timestamp::UNIX_EPOCH);

    let probes = a.tick(Timestamp::UNIX_EPOCH);
    a.ack_probe(&probes, (addr(1), addr(3)), Timestamp::UNIX_EPOCH + ms(10));
    a.ack_probe(&probes, (addr(1), addr(5)), Timestamp::UNIX_EPOCH + ms(200));

    assert_eq!(a.primary(), Some((addr(1), addr(3))));
}

#[test]
fn a_worse_tier_probe_never_demotes_the_primary() {
    let (mut a, t0) = direct_primary_with_relay_fallback(); // primary (1,3), host
    prove_pair_alive(&mut a, (addr(2), addr(4)), t0 + secs(1)); // relay answers

    assert_eq!(
        a.primary(),
        Some((addr(1), addr(3))),
        "a worse-tier reply must not demote the host primary",
    );
}

#[test]
fn a_primary_reply_does_not_promote_a_quiet_pair_on_its_stale_rtt() {
    let mut a = agent_with_relay_pairs();
    a.add_remote_candidate(Candidate::host(addr(5)), Timestamp::UNIX_EPOCH);
    bootstrap_primary(&mut a, (addr(2), addr(4)), Timestamp::UNIX_EPOCH);

    let probes = a.tick(Timestamp::UNIX_EPOCH);
    a.ack_probe(&probes, (addr(1), addr(3)), Timestamp::UNIX_EPOCH + ms(10));
    a.ack_probe(&probes, (addr(1), addr(5)), Timestamp::UNIX_EPOCH + ms(30));
    assert_eq!(a.primary(), Some((addr(1), addr(3))));

    // (1,5) spends its budget and goes quiet; the primary's keepalive reply
    // then measures it as slower than (1,5)'s last RTT.
    let _ = a.advance(Timestamp::UNIX_EPOCH, Timestamp::UNIX_EPOCH + secs(60));
    let keepalive_at = a.poll_timeout().unwrap();
    let keepalive = a.tick(keepalive_at);
    a.ack_probe(&keepalive, (addr(1), addr(3)), keepalive_at + ms(200));

    assert_eq!(
        a.primary(),
        Some((addr(1), addr(3))),
        "only the replying pair may displace the primary",
    );
}

#[test]
fn a_non_primary_pair_goes_quiet_after_its_probe_budget() {
    let mut a = agent_with_relay_pairs();
    // Adopt (2,4) as primary so the budget applies to the other pairs.
    bootstrap_primary(&mut a, (addr(2), addr(4)), Timestamp::UNIX_EPOCH);
    a.drain_events();

    // (1,3) never answers; with a primary in hand it hunts only PROBE_BUDGET
    // times, then stops.
    let dead = (addr(1), addr(3));
    let activity = a.advance(Timestamp::UNIX_EPOCH, Timestamp::UNIX_EPOCH + secs(60));
    assert_eq!(
        activity.probes_for(dead).len() as u32,
        PROBE_BUDGET,
        "a non-primary pair fires exactly its budget then goes quiet",
    );
}

#[test]
fn a_pathless_agent_probes_forever() {
    // Establish (adopting the init's relay path), then lose the primary by
    // dropping its remote candidate, with nothing else answering.
    let mut a = agent_with_relay_pairs();
    let mut hs = Handshake::new(Timestamp::UNIX_EPOCH);
    let _ = a.receive(
        &mut hs.responder,
        &mut hs.responder_interface,
        &hs.init,
        (addr(2), addr(4)),
        Timestamp::UNIX_EPOCH,
    );
    a.confirm_session(Timestamp::UNIX_EPOCH);
    assert_eq!(a.primary(), Some((addr(2), addr(4))));
    a.drain_events();
    let _ = a.transmits();

    assert!(
        a.remove_remote_candidate(&Candidate::relayed(addr(4), addr(4)), Timestamp::UNIX_EPOCH)
    );
    assert_eq!(a.primary(), None, "losing the primary's remote clears it");

    // With no primary, probing never stops.
    let activity = a.advance(Timestamp::UNIX_EPOCH, Timestamp::UNIX_EPOCH + secs(30));
    assert!(
        activity.probes_for((addr(1), addr(3))).len() as u32 > PROBE_BUDGET,
        "without a primary, pairs keep probing past the budget",
    );
}

#[test]
fn a_reply_with_a_stale_pair_id_is_ignored() {
    let mut a = agent_with_relay_pairs();
    bootstrap_primary(&mut a, (addr(2), addr(4)), Timestamp::UNIX_EPOCH);
    a.drain_events();

    let probes = a.tick(Timestamp::UNIX_EPOCH);
    let probe = extract_probe_for(&probes, (addr(1), addr(3)));

    // Reply carrying a different id than the pair was probed with.
    let stale_id = probe.id.wrapping_add(1);
    a.handle_probe(
        echo_reply(stale_id, probe.seq),
        (addr(1), addr(3)),
        Timestamp::UNIX_EPOCH + ms(30),
    );

    assert_eq!(
        a.primary(),
        Some((addr(2), addr(4))),
        "a reply whose id doesn't match the pair must not measure it",
    );
}

#[test]
fn only_the_first_probe_reply_on_a_pair_validates_its_path() {
    let mut a = agent_with_relay_pairs();
    bootstrap_primary(&mut a, (addr(2), addr(4)), Timestamp::UNIX_EPOCH);

    let probes = a.tick(Timestamp::UNIX_EPOCH);
    a.ack_probe(&probes, (addr(2), addr(4)), Timestamp::UNIX_EPOCH + ms(30));

    assert_eq!(
        a.poll_event(),
        Some(Event::PathValidated {
            local: addr(2),
            remote: addr(4),
        }),
    );

    let next_burst = Timestamp::UNIX_EPOCH + PROBE_BURST_GAPS[0];
    let probes = a.tick(next_burst);
    a.ack_probe(&probes, (addr(2), addr(4)), next_burst + ms(30));

    assert_eq!(a.poll_event(), None);
}

// --- WireGuard distress ---

#[test]
fn a_single_unanswered_rekey_is_not_distress() {
    let (mut a, t0) = direct_primary_with_relay_fallback();
    a.send_handshake_initiation(handshake_init_bytes(), t0 + secs(1));
    assert_eq!(
        a.primary(),
        Some((addr(1), addr(3))),
        "one re-key can be ordinary loss; it must not clear the primary",
    );
}

#[test]
fn a_second_unanswered_rekey_clears_the_primary_and_reprobes() {
    let (mut a, t0) = direct_primary_with_relay_fallback();

    let mut t = t0;
    for _ in 0..REKEY_DISTRESS_ATTEMPTS {
        t += secs(1);
        a.send_handshake_initiation(handshake_init_bytes(), t);
        let _ = a.transmits();
    }
    assert_eq!(a.primary(), None, "the distress re-key cleared the primary");

    // The relay pair answers a probe and takes over.
    prove_pair_alive(&mut a, (addr(2), addr(4)), t);
    assert_eq!(a.primary(), Some((addr(2), addr(4))));
}

#[test]
fn an_answered_rekey_resets_the_distress_count() {
    let (mut a, t0) = direct_primary_with_relay_fallback();

    a.send_handshake_initiation(handshake_init_bytes(), t0 + secs(1));
    let _ = a.transmits();

    // A response answers it, resetting the count. It must differ from the
    // bootstrap response, which is dropped as a duplicate.
    let mut hs = Handshake::new_seeded(t0, 1).with_response(t0);
    let _ = a.receive(
        &mut hs.initiator,
        &mut hs.initiator_interface,
        &hs.response,
        (addr(1), addr(3)),
        t0 + secs(1),
    );
    a.drain_events();
    let _ = a.transmits();

    // The next unanswered re-key is only the first again: no distress.
    a.send_handshake_initiation(handshake_init_bytes(), t0 + secs(2));
    assert_eq!(
        a.primary(),
        Some((addr(1), addr(3))),
        "an answered re-key reset the count, so this lone one is not distress",
    );
}

#[test]
fn a_primary_change_resets_the_distress_count() {
    // Distress is scoped to the current primary: a count that climbed on the
    // previous primary must not carry over and trip distress early on the next.
    let mut a = agent_with_relay_pairs();
    bootstrap_primary(&mut a, (addr(2), addr(4)), Timestamp::UNIX_EPOCH);
    assert_eq!(a.primary(), Some((addr(2), addr(4))));

    // One unanswered re-key on the relay primary: the count is now 1.
    a.send_handshake_initiation(handshake_init_bytes(), Timestamp::UNIX_EPOCH);
    let _ = a.transmits();

    // A host probe reply promotes the primary, which resets the count.
    let probes = a.tick(Timestamp::UNIX_EPOCH);
    a.ack_probe(&probes, (addr(1), addr(3)), Timestamp::UNIX_EPOCH + ms(30));
    assert_eq!(a.primary(), Some((addr(1), addr(3))));

    // The first unanswered re-key on the new primary is only the first again;
    // without the reset the carried-over count would clear it here.
    a.send_handshake_initiation(handshake_init_bytes(), Timestamp::UNIX_EPOCH + secs(1));
    assert_eq!(
        a.primary(),
        Some((addr(1), addr(3))),
        "the distress count restarts with the new primary",
    );
}

#[test]
fn a_second_peer_rekey_without_data_clears_the_primary() {
    let (mut a, t0) = direct_primary_with_relay_fallback();

    let mut t = t0;
    for i in 0..REKEY_DISTRESS_ATTEMPTS {
        t += secs(1);
        let mut hs = Handshake::new_seeded(t0, u8::try_from(i).unwrap());
        let _ = a.receive(
            &mut hs.responder,
            &mut hs.responder_interface,
            &hs.init,
            (addr(2), addr(4)),
            t,
        );
    }
    a.drain_events();
    let _ = a.transmits();

    assert_eq!(
        a.primary(),
        None,
        "repeated peer re-keys with no data are distress; the primary is cleared",
    );
}

#[test]
fn peer_data_resets_the_peer_rekey_count() {
    let (mut a, t0) = direct_primary_with_relay_fallback();

    // Many peer re-keys, but data flows in between each: never distress.
    let mut t = t0;
    for i in 0..(REKEY_DISTRESS_ATTEMPTS + 2) {
        t += secs(1);
        let mut hs = Handshake::new_seeded(t0, u8::try_from(i).unwrap());
        let _ = a.receive(
            &mut hs.responder,
            &mut hs.responder_interface,
            &hs.init,
            (addr(2), addr(4)),
            t,
        );
        a.handle_inbound_data(t);
    }
    a.drain_events();
    let _ = a.transmits();

    assert_eq!(
        a.primary(),
        Some((addr(1), addr(3))),
        "data between re-keys resets the count, so it never reaches distress",
    );
}

#[test]
fn unauthenticated_peer_data_does_not_reset_the_peer_rekey_count() {
    let (mut a, t0) = direct_primary_with_relay_fallback();

    let mut t = t0;
    for i in 0..REKEY_DISTRESS_ATTEMPTS {
        t += secs(1);
        let mut hs = Handshake::new_seeded(t0, u8::try_from(i).unwrap());
        let _ = a.receive(
            &mut hs.responder,
            &mut hs.responder_interface,
            &hs.init,
            (addr(2), addr(4)),
            t,
        );
        let _ = a.receive(
            &mut reject_all(),
            &mut hs.responder_interface,
            &data_packet_bytes(),
            (addr(2), addr(4)),
            t,
        );
    }
    a.drain_events();
    let _ = a.transmits();

    assert_eq!(
        a.primary(),
        None,
        "forged data between re-keys must not mask distress",
    );
}

// --- new candidate ---

#[test]
fn a_new_candidate_clears_the_primary_and_reprobes() {
    let (mut a, t0) = direct_primary_with_relay_fallback(); // primary (1,3)
    a.drain_events();

    a.add_remote_candidate(Candidate::host(addr(5)), t0 + secs(1));
    assert_eq!(
        a.primary(),
        None,
        "a new candidate may be a better path; the primary is re-evaluated",
    );

    // The old primary re-confirms within a round trip.
    prove_pair_alive(&mut a, (addr(1), addr(3)), t0 + secs(1));
    assert_eq!(a.primary(), Some((addr(1), addr(3))));
}

// --- roam recovery ---

#[test]
fn roam_recovers_the_data_path_via_probes_without_a_handshake() {
    let mut a = Agent::new();
    a.add_local_candidate(Candidate::host(addr(1)), Timestamp::UNIX_EPOCH);
    a.add_remote_candidate(Candidate::host(addr(9)), Timestamp::UNIX_EPOCH);
    bootstrap_primary(&mut a, (addr(1), addr(9)), Timestamp::UNIX_EPOCH);
    assert_eq!(a.primary(), Some((addr(1), addr(9))));
    a.drain_events();

    // Roam: local candidates gone, session kept.
    let t1 = Timestamp::UNIX_EPOCH + secs(60);
    a.rebuild(|_| true, t1);
    assert_eq!(a.primary(), None);

    // A new local candidate pairs with the surviving remote and probes.
    a.add_local_candidate(Candidate::host(addr(5)), t1);
    let recovery = a.advance(t1, t1 + secs(1));
    let probes = recovery.probes_for((addr(5), addr(9)));
    assert!(!probes.is_empty(), "roamed pair probes without a handshake");

    a.handle_probe(
        echo_reply(probes[0].id, probes[0].seq),
        (addr(5), addr(9)),
        t1 + ms(50),
    );
    assert_eq!(
        a.primary(),
        Some((addr(5), addr(9))),
        "the first probe reply restores the data path",
    );
    assert!(
        recovery
            .transmits
            .iter()
            .all(|(_, t)| matches!(t.payload, Payload::ProbeRequest(_) | Payload::ProbeReply(_))),
        "recovery needs no handshake traffic",
    );
}

// --- relay invalidation ---

#[test]
fn invalidated_relay_primary_fails_over_to_remote_relay_and_back() {
    let mut a = Agent::new();

    let local_relay = Candidate::relayed(addr(2), addr(2));
    a.add_local_candidate(Candidate::host(addr(1)), Timestamp::UNIX_EPOCH);
    a.add_local_candidate(local_relay, Timestamp::UNIX_EPOCH);
    a.add_remote_candidate(Candidate::host(addr(9)), Timestamp::UNIX_EPOCH);
    a.add_remote_candidate(Candidate::relayed(addr(4), addr(4)), Timestamp::UNIX_EPOCH);

    // Direct pairs never answer in this scenario: only relayed paths work.
    let via_own_relay = (addr(2), addr(9));
    let via_remote_relay = (addr(1), addr(4));

    bootstrap_primary(&mut a, via_own_relay, Timestamp::UNIX_EPOCH);
    let probes = a.tick(Timestamp::UNIX_EPOCH);
    a.ack_probe(&probes, via_own_relay, Timestamp::UNIX_EPOCH + ms(30));
    assert_eq!(a.primary(), Some(via_own_relay));
    a.drain_events();
    let _ = a.transmits();

    // Our relay allocation dies while carrying the traffic.
    let t1 = Timestamp::UNIX_EPOCH + secs(2);
    assert!(a.remove_local_candidate(&local_relay, t1));
    assert_eq!(
        a.primary(),
        None,
        "losing the in-use relay must clear the primary",
    );

    let recovery = a.advance(t1, t1 + secs(1));
    assert!(
        recovery
            .transmits
            .iter()
            .any(|(at, t)| *at == t1 && (t.local, t.remote) == via_remote_relay),
        "the pair via the remote's relay must be probed right away",
    );
    assert!(
        recovery.transmits.iter().all(|(_, t)| t.local != addr(2)),
        "pairs through the dead relay must not be probed",
    );

    // The remote's relay answers: pathless selection adopts it, keeping the
    // connection alive without our own relay.
    let probe = &recovery.probes_for(via_remote_relay)[0];
    a.handle_probe(
        echo_reply(probe.id, probe.seq),
        via_remote_relay,
        t1 + ms(50),
    );
    assert_eq!(a.primary(), Some(via_remote_relay));
    a.drain_events();

    // A replacement allocation arrives. Both relayed paths answer; ours wins
    // the ranking (the relay is on our end, not the remote's).
    let t2 = t1 + secs(2);
    let new_relay = Candidate::relayed(addr(6), addr(6));
    a.add_local_candidate(new_relay, t2);
    let via_new_relay = (addr(6), addr(9));

    let rediscovery = a.advance(t2, t2 + secs(1));

    let probe = &rediscovery.probes_for(via_remote_relay)[0];
    a.handle_probe(
        echo_reply(probe.id, probe.seq),
        via_remote_relay,
        t2 + secs(1),
    );
    assert_eq!(a.primary(), Some(via_remote_relay));

    let probe = &rediscovery.probes_for(via_new_relay)[0];
    a.handle_probe(echo_reply(probe.id, probe.seq), via_new_relay, t2 + secs(1));
    assert_eq!(
        a.primary(),
        Some(via_new_relay),
        "the connection must move back onto our own relay",
    );
}

#[test]
fn signaled_candidate_promotes_a_peer_reflexive_remote_in_place() {
    // A peer behind symmetric NAT reaches us from an unadvertised mapping; we
    // register it peer-reflexive and measure it. When the portal later signals
    // the peer's real candidate for that same address, it must promote the
    // existing pair in place — keeping its primary/RTT/schedule — not treat it
    // as new, which would overwrite the pair's `PairState` and re-probe.
    let mut a = Agent::new();
    a.add_local_candidate(Candidate::host(addr(1)), Timestamp::UNIX_EPOCH);

    // An inbound init from an unadvertised address registers it peer-reflexive
    // and, as the establishing init, adopts the pair as the primary.
    let mut hs = Handshake::new(Timestamp::UNIX_EPOCH);
    let _ = a.receive(
        &mut hs.responder,
        &mut hs.responder_interface,
        &hs.init,
        (addr(1), addr(9)),
        Timestamp::UNIX_EPOCH,
    );
    a.confirm_session(Timestamp::UNIX_EPOCH);
    assert_eq!(a.primary(), Some((addr(1), addr(9))));

    // Measure the pair so it carries an RTT worth preserving.
    prove_pair_alive(&mut a, (addr(1), addr(9)), Timestamp::UNIX_EPOCH + secs(1));
    a.drain_events();
    let _ = a.transmits();

    // The portal signals the peer's real srflx candidate for the same address
    // (same public addr, a distinct base), so it differs from the stored
    // peer-reflexive candidate and would otherwise be treated as brand-new.
    a.add_remote_candidate(
        Candidate::server_reflexive(addr(9), addr(99)),
        Timestamp::UNIX_EPOCH + secs(2),
    );

    assert_eq!(
        a.primary(),
        Some((addr(1), addr(9))),
        "the signaled candidate promotes the peer-reflexive pair in place, \
         keeping the primary rather than clearing and re-probing",
    );
    assert!(
        a.poll_event().is_none(),
        "promotion in place changes no primary and emits no event",
    );
}

#[test]
fn a_peer_reflexive_remote_stays_peer_reflexive_until_signaled() {
    let mut a = Agent::new();
    a.add_local_candidate(Candidate::host(addr(1)), Timestamp::UNIX_EPOCH);

    let mut hs = Handshake::new(Timestamp::UNIX_EPOCH);
    let _ = a.receive(
        &mut hs.responder,
        &mut hs.responder_interface,
        &hs.init,
        (addr(1), addr(9)),
        Timestamp::UNIX_EPOCH,
    );
    assert_eq!(remote_kind(&a, addr(9)), Some(CandidateKind::PeerReflexive));

    a.rebuild(|_| false, Timestamp::UNIX_EPOCH);
    assert_eq!(
        remote_kind(&a, addr(9)),
        Some(CandidateKind::PeerReflexive),
        "a rebuild keeps the kind"
    );

    a.add_remote_candidate(Candidate::relayed(addr(9), addr(99)), Timestamp::UNIX_EPOCH);
    assert_eq!(
        remote_kind(&a, addr(9)),
        Some(CandidateKind::Relayed),
        "signaling promotes the remote"
    );
}

// --- test harness ---

type Pair = (SocketAddr, SocketAddr);

fn addr(p: u16) -> SocketAddr {
    format!("127.0.0.1:{p}").parse().unwrap()
}

fn ms(n: u64) -> Duration {
    Duration::from_millis(n)
}

fn secs(n: u64) -> Duration {
    Duration::from_secs(n)
}

fn remote_kind(a: &Agent, remote: SocketAddr) -> Option<CandidateKind> {
    a.remote_candidates()
        .find(|c| c.addr() == remote)
        .map(|c| c.kind())
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum EchoKind {
    Request,
    Reply,
}

#[derive(Clone, Copy)]
struct ProbeFields {
    kind: EchoKind,
    id: u16,
    seq: u16,
}

fn parse_probe(packet: &IpPacket) -> Option<ProbeFields> {
    if packet.source() != IpAddr::V6(PROBE_SRC) || packet.destination() != IpAddr::V6(PROBE_DST) {
        return None;
    }
    let icmp = packet.as_icmpv6()?;
    #[expect(
        clippy::wildcard_enum_match_arm,
        reason = "We only want to match on these variants"
    )]
    let (kind, header) = match icmp.icmp_type() {
        Icmpv6Type::EchoRequest(h) => (EchoKind::Request, h),
        Icmpv6Type::EchoReply(h) => (EchoKind::Reply, h),
        _ => return None,
    };
    Some(ProbeFields {
        kind,
        id: header.id,
        seq: header.seq,
    })
}

fn extract_probe_for(transmits: &[Transmit], pair: Pair) -> ProbeFields {
    let t = transmits
        .iter()
        .find(|t| (t.local, t.remote) == pair && matches!(t.payload, Payload::ProbeRequest(_)))
        .unwrap_or_else(|| panic!("no probe transmit for {pair:?}"));
    let Payload::ProbeRequest(ref packet) = t.payload else {
        unreachable!()
    };
    parse_probe(packet).expect("parses as probe")
}

/// The probe send times of one burst starting at `start`.
#[allow(dead_code)]
fn burst_ladder(start: Timestamp) -> Vec<Timestamp> {
    std::iter::once(start)
        .chain(PROBE_BURST_GAPS.iter().scan(start, |at, gap| {
            *at += *gap;
            Some(*at)
        }))
        .collect()
}

struct Activity {
    transmits: Vec<(Timestamp, Transmit)>,
    #[allow(dead_code)]
    events: Vec<Event>,
}

impl Activity {
    fn probes_for(&self, pair: Pair) -> Vec<ProbeFields> {
        self.transmits
            .iter()
            .filter(|(_, t)| (t.local, t.remote) == pair)
            .filter_map(|(_, t)| match &t.payload {
                Payload::ProbeRequest(packet) | Payload::ProbeReply(packet) => parse_probe(packet),
                Payload::HandshakeInitiation(_)
                | Payload::HandshakeResponse(_)
                | Payload::Keepalive(_) => None,
            })
            .filter(|p| p.kind == EchoKind::Request)
            .collect()
    }
}

fn anchor() -> clock::Anchor {
    clock::Anchor {
        timestamp: Timestamp::UNIX_EPOCH,
        instant: std::time::Instant::now(),
    }
}

trait AgentExt {
    fn receive(
        &mut self,
        tunnel: &mut sanstun::Tunnel,
        interface: &mut sanstun::Interface,
        bytes: &[u8],
        path: Pair,
        now: Timestamp,
    ) -> Result<(), sanstun::Error>;
    fn transmits(&mut self) -> Vec<Transmit>;
    fn drain_events(&mut self);
    fn tick(&mut self, now: Timestamp) -> Vec<Transmit>;
    fn ack_probe(&mut self, transmits: &[Transmit], pair: Pair, reply_at: Timestamp);
    fn advance(&mut self, start: Timestamp, end: Timestamp) -> Activity;
}

impl AgentExt for Agent {
    fn receive(
        &mut self,
        tunnel: &mut sanstun::Tunnel,
        interface: &mut sanstun::Interface,
        bytes: &[u8],
        path: Pair,
        now: Timestamp,
    ) -> Result<(), sanstun::Error> {
        let Ok(sanstun::Received::Message(packet)) =
            interface.receive(path.1, bytes, anchor().to_instant(now))
        else {
            panic!("expected a verified packet");
        };
        match packet {
            sanstun::ReceivedMessage::HandshakeInitiation(init) => {
                self.handle_handshake_initiation(tunnel, init, path, now, &anchor())
            }
            sanstun::ReceivedMessage::HandshakeResponse(response) => {
                self.handle_handshake_response(tunnel, response, bytes, path, now, &anchor())
            }
            sanstun::ReceivedMessage::CookieReply(reply) => {
                tunnel.handle_cookie_reply(reply, anchor().to_instant(now))
            }
            sanstun::ReceivedMessage::TransportData(data) => tunnel
                .begin_decapsulate(data, anchor().to_instant(now))
                .map(drop),
        }
    }

    fn transmits(&mut self) -> Vec<Transmit> {
        std::iter::from_fn(|| self.poll_transmit()).collect()
    }

    fn drain_events(&mut self) {
        while self.poll_event().is_some() {}
    }

    fn tick(&mut self, now: Timestamp) -> Vec<Transmit> {
        self.handle_timeout(now);
        self.transmits()
    }

    fn ack_probe(&mut self, transmits: &[Transmit], pair: Pair, reply_at: Timestamp) {
        let probe = extract_probe_for(transmits, pair);
        self.handle_probe(echo_reply(probe.id, probe.seq), pair, reply_at);
    }

    fn advance(&mut self, start: Timestamp, end: Timestamp) -> Activity {
        let mut activity = Activity {
            transmits: Vec::new(),
            events: Vec::new(),
        };
        let mut now = start;

        for _ in 0..10_000 {
            self.handle_timeout(now);
            activity
                .transmits
                .extend(self.transmits().into_iter().map(|t| (now, t)));
            activity
                .events
                .extend(std::iter::from_fn(|| self.poll_event()));

            match self.poll_timeout() {
                Some(next) if next <= end => now = next.max(now),
                _ => return activity,
            }
        }

        panic!("agent did not go quiet between {start:?} and {end:?}");
    }
}

// --- shared fixtures ---

fn agent_with_relay_pairs() -> Agent {
    let mut a = Agent::new();
    a.add_local_candidate(Candidate::host(addr(1)), Timestamp::UNIX_EPOCH);
    a.add_local_candidate(Candidate::relayed(addr(2), addr(2)), Timestamp::UNIX_EPOCH);
    a.add_remote_candidate(Candidate::host(addr(3)), Timestamp::UNIX_EPOCH);
    a.add_remote_candidate(Candidate::relayed(addr(4), addr(4)), Timestamp::UNIX_EPOCH);
    a
}

/// A host↔host primary at `(1, 3)` (promoted over a relay preliminary) with a
/// relay pair `(2, 4)` as the fail-over target.
fn direct_primary_with_relay_fallback() -> (Agent, Timestamp) {
    let mut a = agent_with_relay_pairs();
    bootstrap_primary(&mut a, (addr(2), addr(4)), Timestamp::UNIX_EPOCH);

    let probes = a.tick(Timestamp::UNIX_EPOCH);
    a.ack_probe(&probes, (addr(1), addr(3)), Timestamp::UNIX_EPOCH + ms(30));
    assert_eq!(a.primary(), Some((addr(1), addr(3))));
    a.drain_events();
    let _ = a.transmits();

    (a, Timestamp::UNIX_EPOCH)
}

/// Simulate the peer probing us on `pair` and us measuring it: the inbound
/// request triggers a probe back, which we then answer.
fn prove_pair_alive(a: &mut Agent, pair: Pair, now: Timestamp) {
    a.handle_probe(echo_request(0, 999), pair, now);
    let _ = a.transmits();

    let probes = a.tick(now);
    let probe = extract_probe_for(&probes, pair);
    a.handle_probe(echo_reply(probe.id, probe.seq), pair, now + ms(20));
}

fn handshake_init_bytes() -> sanstun::Datagram {
    Handshake::new(Timestamp::UNIX_EPOCH).init
}

/// Synthetic data packet: only the type byte and a length past the data
/// overhead matter for it to parse as `PacketData`.
fn data_packet_bytes() -> Vec<u8> {
    let mut bytes = vec![0u8; 32];
    bytes[0] = 4;
    bytes
}

fn bootstrap_primary(a: &mut Agent, recv_path: Pair, now: Timestamp) {
    let mut hs = Handshake::new(now).with_response(now);
    let _ = a.receive(
        &mut hs.initiator,
        &mut hs.initiator_interface,
        &hs.response,
        recv_path,
        now,
    );
    a.drain_events();
    let _ = a.transmits();
}

struct Handshake {
    initiator: sanstun::Tunnel,
    initiator_interface: sanstun::Interface,
    responder: sanstun::Tunnel,
    responder_interface: sanstun::Interface,
    init: sanstun::Datagram,
    response: Vec<u8>,
}

impl Handshake {
    fn new(now: Timestamp) -> Self {
        Self::new_seeded(now, 0)
    }

    /// `seed` varies the initiator's ephemeral so distinct handshakes produce
    /// distinct init bytes (else they'd be dropped as duplicates).
    fn new_seeded(now: Timestamp, seed: u8) -> Self {
        let mut initiator_interface = interface(now, seed * 2, 1);
        let mut responder_interface = interface(now, seed * 2 + 1, 2);

        let mut initiator = initiator_interface
            .new_tunnel(
                responder_interface.static_public(),
                sanstun::TunnelConfig::default(),
                anchor().to_instant(now),
            )
            .unwrap();
        let responder = responder_interface
            .new_tunnel(
                initiator_interface.static_public(),
                sanstun::TunnelConfig::default(),
                anchor().to_instant(now),
            )
            .unwrap();

        let init = initiator
            .restart_handshake(anchor().to_instant(now))
            .expect("expected init");

        Self {
            initiator,
            initiator_interface,
            responder,
            responder_interface,
            init,
            response: Vec::new(),
        }
    }

    fn with_response(mut self, now: Timestamp) -> Self {
        let Ok(sanstun::Received::Message(sanstun::ReceivedMessage::HandshakeInitiation(init))) =
            self.responder_interface.receive(
                "127.0.0.1:1".parse().unwrap(),
                &self.init,
                anchor().to_instant(now),
            )
        else {
            panic!("expected init");
        };
        let response = self
            .responder
            .handle_handshake_initiation(init, anchor().to_instant(now))
            .unwrap();
        self.response = response.to_vec();
        self
    }
}

fn interface(now: Timestamp, seed: u8, static_private: u8) -> sanstun::Interface {
    sanstun::Interface::new(
        Zeroizing::new([seed; 32]),
        anchor().to_instant(now),
        Duration::from_secs(1),
    )
    .with_static_private(sanstun::StaticSecret::from(Zeroizing::new(
        [static_private; 32],
    )))
}

/// Mismatched keypair: every message is rejected.
fn reject_all() -> sanstun::Tunnel {
    let peer = interface(Timestamp::UNIX_EPOCH, 98, 4).static_public();

    interface(Timestamp::UNIX_EPOCH, 99, 3)
        .new_tunnel(
            peer,
            sanstun::TunnelConfig::default(),
            anchor().to_instant(Timestamp::UNIX_EPOCH),
        )
        .unwrap()
}

fn echo_request(id: u16, seq: u16) -> Probe {
    let packet = ip_packet::make::icmp_request_packet(
        IpAddr::V6(PROBE_SRC),
        IpAddr::V6(PROBE_DST),
        seq,
        id,
        &[],
    )
    .expect("magic addresses always fit");

    Probe::try_parse(&packet).expect("is a probe")
}

fn echo_reply(id: u16, seq: u16) -> Probe {
    let packet = ip_packet::make::icmp_reply_packet(
        IpAddr::V6(PROBE_SRC),
        IpAddr::V6(PROBE_DST),
        seq,
        id,
        &[],
    )
    .expect("magic addresses always fit");

    Probe::try_parse(&packet).expect("is a probe")
}
