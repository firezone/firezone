//
//  IPCClientTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import NetworkExtension
  import Testing

  @testable import FirezoneKit

  @MainActor
  @Suite("IPCClient", .timeLimit(.minutes(1)))
  struct IPCClientTests {
    @Test("A start carries the optional certificate and no token")
    func startPayload() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let reference = Data([0xAA, 0xBB])

      try IPCClient.start(session: mac.tunnel, identityReference: reference)

      let options = try #require(mac.tunnel.starts.first)
      #expect(options["authentication"] as? String == "tokenAndCertificate")
      #expect(options["identityReference"] as? Data == reference)
      #expect(options["token"] == nil)
    }

    @Test("A message wakes a stopped tunnel for its answer and stops it again")
    func messageToAStoppedTunnel() async throws {
      let mac = try await FakeMac(machineToken: "machine")
      defer { mac.shutDown() }

      let status = try await IPCClient.status(session: mac.tunnel)

      #expect(status == .disconnected)
      #expect(mac.tunnel.starts.count == 1)
      #expect(mac.tunnel.status == .disconnected)
      #expect(mac.connlib.sessions.isEmpty)
    }

    @Test("A start right after a message is not lost")
    func startAfterMessage() async throws {
      let mac = try await FakeMac(machineToken: "machine")
      defer { mac.shutDown() }

      try await IPCClient.drainFlowLogs(session: mac.tunnel)
      try IPCClient.start(session: mac.tunnel)

      try await mac.connlib.acceptSession()
      try await waitUntil { mac.tunnel.status == .connected }
    }

    @Test("A message leaves a running tunnel alone", arguments: RunningStatus.allCases)
    func messageToARunningTunnel(status: RunningStatus) async throws {
      let mac = try await FakeMac(machineToken: "machine")
      defer { mac.shutDown() }
      try await bringUp(mac, until: status)

      try await IPCClient.drainFlowLogs(session: mac.tunnel)

      #expect(mac.tunnel.status == status.vpnStatus)
      #expect(mac.tunnel.starts.count == 1)
      #expect(mac.connlib.sessions.count == 1)
      #expect(mac.connlib.sessions.first?.hasEnded == false)
    }

    @Test("Polling never starts a stopped tunnel")
    func pollingAStoppedTunnel() async throws {
      let mac = try await FakeMac(machineToken: "machine")
      defer { mac.shutDown() }

      _ = try await IPCClient.pollUpdates(session: mac.tunnel, currentHash: Data())

      #expect(mac.tunnel.starts.isEmpty)
      #expect(mac.tunnel.status == .disconnected)
    }

    @Test("Without a VPN profile, a message is refused")
    func messageWithoutProfile() async throws {
      let mac = try await FakeMac(machineToken: "machine")
      defer { mac.shutDown() }
      mac.tunnel.removeProfile()
      try await waitUntil { mac.tunnel.status == .invalid }

      await #expect(throws: IPCClient.Error.self) {
        try await IPCClient.drainFlowLogs(session: mac.tunnel)
      }
      #expect(mac.tunnel.starts.isEmpty)
    }

    @Test(
      "A running tunnel is down once it is reported as stopped", arguments: RunningStatus.allCases)
    func stopIfRunning(status: RunningStatus) async throws {
      let mac = try await FakeMac(machineToken: "machine")
      defer { mac.shutDown() }
      try await bringUp(mac, until: status)

      let stopped = await IPCClient.stopIfRunning(session: mac.tunnel)

      #expect(stopped)
      #expect(mac.tunnel.status == .disconnected)
      #expect(mac.connlib.sessions.first?.hasEnded == true)
    }

    @Test("A tunnel that is already down is not reported as stopped")
    func stopIfNotRunning() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }

      let stopped = await IPCClient.stopIfRunning(session: mac.tunnel)

      #expect(!stopped)
    }

    enum RunningStatus: CaseIterable {
      case connecting, connected, reasserting

      var vpnStatus: NEVPNStatus {
        switch self {
        case .connecting: .connecting
        case .connected: .connected
        case .reasserting: .reasserting
        }
      }
    }

    private func bringUp(_ mac: FakeMac, until status: RunningStatus) async throws {
      try IPCClient.start(session: mac.tunnel)
      try await waitUntil { !mac.connlib.sessions.isEmpty }
      if status == .connecting { return }

      try await mac.connlib.acceptSession()
      try await waitUntil { mac.tunnel.status == .connected }
      if status == .reasserting { mac.tunnel.reasserting = true }
    }
  }
#endif
