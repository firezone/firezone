//
//  IPCClientTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
import NetworkExtension
import Testing

@testable import FirezoneKit

@Suite("IPCClient")
@MainActor
struct IPCClientTests {
  @Test("A start carries the optional certificate and no token")
  func startPayload() throws {
    let session = MockTunnelSession(status: .disconnected)
    let reference = Data([0xAA, 0xBB])

    try IPCClient.start(session: session, identityReference: reference)

    let options = try #require(session.starts.first)
    #expect(options["authentication"] as? String == "tokenAndCertificate")
    #expect(options["identityReference"] as? Data == reference)
    #expect(options["token"] == nil)
  }

  @Test("Polling decodes state and notifications from one response")
  func pollUpdates() async throws {
    let previousHash = Data([0x01, 0x02])
    let stateChange = try #require(
      try ConnlibState.makeIfChanged(
        resources: nil,
        isLogStreamingActive: false,
        comparedTo: previousHash
      )
    )
    let notification = UnreachableResource(resourceId: "resource-1", reason: .offline)
    let session = MockTunnelSession(status: .connected)
    session.notifications = [notification]

    let decoded = try await IPCClient.pollUpdates(
      session: session,
      currentHash: previousHash
    )

    #expect(decoded.stateHash == stateChange.hash)
    #expect(decoded.notifications == [notification])
    #expect(session.messages.count == 1)
    guard case .pollUpdates(let request) = session.messages[0] else {
      Issue.record("Expected a pollUpdates message")
      return
    }
    #expect(request.stateHash == previousHash)
  }

  @Test("status returns what the extension said")
  func statusReturnsTheExtensionsAnswer() async throws {
    let session = MockTunnelSession(status: .connected, actorName: "Jane Doe")
    session.accountSlug = "acme"

    let status = try await IPCClient.status(session: session)

    #expect(status == .connected(accountSlug: "acme", actorName: "Jane Doe"))
    #expect(session.messages.count == 1)
    guard case .getStatus = session.messages[0] else {
      Issue.record("Expected a getStatus message")
      return
    }
    #expect(session.starts.isEmpty)
  }

  @Test("status wakes a stopped tunnel for its answer and stops it again")
  func statusCycleStartsAStoppedTunnel() async throws {
    let session = MockTunnelSession(status: .disconnected)

    let status = try await IPCClient.status(session: session)

    #expect(status == .disconnected)
    #expect(session.starts.count == 1)
    #expect(session.starts.first?["cycleStart"] as? Bool == true)
    #expect(session.status == .disconnected)
  }

  @Test("A running tunnel is stopped and reported")
  func stopIfRunningStopsRunningTunnel() async {
    for status in [NEVPNStatus.connected, .connecting, .reasserting] {
      let session = MockTunnelSession(status: status)

      let stopped = await IPCClient.stopIfRunning(session: session)

      #expect(stopped)
      #expect(session.status == .disconnected)
    }
  }

  @Test("A tunnel that is already down is left alone")
  func stopIfRunningLeavesStoppedTunnelAlone() async {
    for status in [NEVPNStatus.disconnected, .invalid] {
      let session = MockTunnelSession(status: status)

      let stopped = await IPCClient.stopIfRunning(session: session)

      #expect(!stopped)
      #expect(session.status == status)
    }
  }

  @Test("Polling never starts a stopped tunnel")
  func pollUpdatesDoesNotCycleStart() async {
    for status in [NEVPNStatus.disconnected, .disconnecting, .invalid] {
      let session = MockTunnelSession(status: status)

      _ = try? await IPCClient.pollUpdates(session: session, currentHash: Data())

      #expect(session.starts.isEmpty)
      #expect(session.status == status)
    }
  }

  @Test("A running tunnel is left alone")
  func drainDoesNotCycleRunningTunnel() async throws {
    for status in [NEVPNStatus.connected, .connecting, .reasserting] {
      let session = MockTunnelSession(status: status)

      try await IPCClient.drainFlowLogs(session: session)

      #expect(session.messages.count == 1)
      #expect(session.starts.isEmpty)
      #expect(session.status == status)
    }
  }

  @Test("An invalid session is refused rather than started")
  func drainRefusesInvalidSession() async {
    let session = MockTunnelSession(status: .invalid)

    await #expect(throws: IPCClient.Error.self) {
      try await IPCClient.drainFlowLogs(session: session)
    }

    #expect(session.starts.isEmpty)
  }

  #if os(macOS)
    @Test("A stopped tunnel is cycle-started and stopped again")
    func drainCycleStartsStoppedTunnel() async throws {
      let session = MockTunnelSession(status: .disconnected)

      try await IPCClient.drainFlowLogs(session: session)

      #expect(session.messages.count == 1)
      #expect(session.starts.count == 1)
      #expect(session.status == .disconnected)
    }
  #endif
}
