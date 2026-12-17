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
  @Test("A token start carries the token and optional certificate")
  func tokenStartPayload() throws {
    let session = MockTunnelSession(status: .disconnected)
    let reference = Data([0xAA, 0xBB])
    let signInSettings = SignInSettings(
      accountSlug: "acme", authURL: "https://auth.example.com", apiURL: "wss://api.example.com")

    try IPCClient.start(
      session: session,
      token: "the-token",
      signInSettings: signInSettings,
      identityReference: reference
    )

    let start = try #require(session.starts.last)
    #expect(start["authentication"] as? String == "tokenAndCertificate")
    #expect(start["token"] as? String == "the-token")
    #expect(start["identityReference"] as? Data == reference)
    let settingsData = try #require(start["signInSettings"] as? Data)
    #expect(
      try PropertyListDecoder().decode(SignInSettings.self, from: settingsData) == signInSettings)
  }

  #if os(iOS)
    @Test("The app reads changes on demand and refreshes current values on resume")
    func providerStream() async throws {
      var requests: [ProviderMessage] = []
      let transport = ProviderMessageTransport { data, reply in
        let message = try PropertyListDecoder().decode(ProviderMessage.self, from: data)
        requests.append(message)
        reply(try PropertyListEncoder().encode([TunnelUpdate.logStreaming(true)]))
      }
      let triggers = AsyncStream<ProviderReadTrigger> { stream in
        stream.yield(.refresh)
        stream.yield(.changesAvailable)
        stream.yield(.refresh)
        stream.finish()
      }
      var events: [TunnelUpdate] = []
      for await event in transport.updates(on: triggers) { events.append(event) }
      #expect(events == Array(repeating: .logStreaming(true), count: 3))
      #expect(
        requests == [
          .getUpdates(includeCurrent: true), .getUpdates(includeCurrent: false),
          .getUpdates(includeCurrent: true),
        ])
    }
  #endif

  @Test(
    "Status requests report the session without starting or stopping it",
    arguments: [NEVPNStatus.connected, .disconnected])
  func status(_ status: NEVPNStatus) async throws {
    let session = MockTunnelSession(status: status, actorName: "Jane")
    session.accountSlug = "acme"
    let expected: TunnelStatus =
      status == .connected
      ? .connected(accountSlug: "acme", actorName: "Jane") : .disconnected
    #expect(try await IPCClient.status(session: session) == expected)
    #expect(session.messages == [.getStatus])
    #expect(session.starts.isEmpty)
    #expect(session.stops == 0)
  }

  @Test(
    "Only a running tunnel is stopped",
    arguments: [NEVPNStatus.connected, .connecting, .reasserting, .disconnected, .invalid])
  func stopIfRunning(_ status: NEVPNStatus) async {
    let session = MockTunnelSession(status: status)
    let running = status != .disconnected && status != .invalid
    #expect(await IPCClient.stopIfRunning(session: session) == running)
    #expect(session.stops == (running ? 1 : 0))
  }

  @Test(
    "Reading resources and draining flow logs leave the tunnel alone",
    arguments: [NEVPNStatus.connected, .connecting, .reasserting, .disconnected, .disconnecting])
  func readOnlyRequests(_ status: NEVPNStatus) async throws {
    let session = MockTunnelSession(status: status)
    #expect(try await IPCClient.resources(session: session) == .loading)
    try await IPCClient.drainFlowLogs(session: session)
    #expect(session.messages == [.getResources, .drainFlowLogs])
    #expect(session.starts.isEmpty)
    #expect(session.stops == 0)
  }

  @Test("An invalid session refuses requests")
  func invalidSession() async {
    let session = MockTunnelSession(status: .invalid)
    await #expect(throws: IPCClient.Error.self) {
      try await IPCClient.drainFlowLogs(session: session)
    }
    await #expect(throws: IPCClient.Error.self) {
      _ = try await IPCClient.resources(session: session)
    }
    #expect(session.starts.isEmpty)
    #expect(session.stops == 0)
    #expect(session.messages.isEmpty)
  }

  @Test("An empty status reply fails after one request")
  func statusDoesNotRetry() async {
    let session = MockTunnelSession(status: .disconnected)
    session.simulateEmptyReply = true
    await #expect(throws: IPCClient.Error.self) {
      _ = try await IPCClient.status(session: session)
    }
    #expect(session.messages == [.getStatus])
  }
}
