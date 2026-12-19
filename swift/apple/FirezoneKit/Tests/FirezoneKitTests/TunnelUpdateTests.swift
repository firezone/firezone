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
}
