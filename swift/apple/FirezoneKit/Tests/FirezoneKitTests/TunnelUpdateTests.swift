//
//  TunnelUpdateTests.swift
//  © 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
import Testing

@testable import FirezoneKit

@Suite("Tunnel updates")
struct TunnelUpdateTests {
  @Test("Each update round-trips independently")
  func roundTrip() throws {
    let device = ConnectedDevice(
      id: "device-1", name: "Device", slug: "device",
      tunIPv4: "100.64.0.1", tunIPv6: "fd00:2021:1111::1")
    let pool = Resource(
      id: "pool", name: "Pool", address: nil, addressDescription: nil,
      status: .unknown, sites: [], type: .devicePool, devices: [device])
    let updates: [TunnelUpdate] = [
      .session(.connecting), .session(.connected(accountSlug: "acme", actorName: "Jane")),
      .resources(.loading), .resources(.loaded([])), .resources(.loaded([pool])),
      .logStreaming(true), .unreachable(UnreachableResource(resourceId: "pool", reason: .offline)),
    ]
    for update in updates {
      let data = try PropertyListEncoder().encode(update)
      #expect(try PropertyListDecoder().decode(TunnelUpdate.self, from: data) == update)
    }
  }

  #if os(iOS)
    @Test(
      "Coalesced changes retain the latest value, and a refresh never replays resource failures")
    func coalescedChanges() throws {
      var pending = PendingTunnelUpdates()
      let now = ContinuousClock.now
      let failure = UnreachableResource(resourceId: "dns", reason: .offline)
      let expired = UnreachableResource(resourceId: "expired", reason: .offline)
      let disabled = UnreachableResource(resourceId: "internet", reason: .versionMismatch)
      pending.record(.resources(.loading))
      pending.record(.resources(.loaded([])))
      pending.record(.unreachable(expired), now: now - .seconds(16))
      pending.record(.unreachable(disabled))
      pending.discardResourceFailures(for: disabled.resourceId)
      pending.record(.unreachable(failure))
      pending.record(.unreachable(failure))

      func read(refresh: Bool = false) throws -> [TunnelUpdate] {
        let data = try pending.drain(includeCurrent: refresh)
        return try PropertyListDecoder().decode([TunnelUpdate].self, from: data)
      }
      #expect(try read() == [.resources(.loaded([])), .unreachable(failure)])
      #expect(try read().isEmpty)
      pending.record(.logStreaming(true))
      #expect(try read() == [.logStreaming(true)])
      #expect(try read(refresh: true) == [.resources(.loaded([])), .logStreaming(true)])
    }
  #endif
}
