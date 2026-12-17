//
//  IPCClientTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
import NetworkExtension
import Testing

@testable import FirezoneKit

// `@unchecked Sendable`: IPCClient and these tests are `@MainActor`, so all access is too.
private final class RecordingTunnelSession: TunnelSessionProtocol, @unchecked Sendable {
  private(set) var status: NEVPNStatus

  private(set) var startTunnelCallCount = 0
  private(set) var stopTunnelCallCount = 0
  private(set) var sentMessages: [ProviderMessage] = []
  private let responseData: Data?

  init(status: NEVPNStatus, responseData: Data? = nil) {
    self.status = status
    self.responseData = responseData
  }

  // swiftlint:disable:next discouraged_optional_collection
  private(set) var startTunnelOptions: [String: Any]?

  // swiftlint:disable:next discouraged_optional_collection
  func startTunnel(options: [String: Any]?) throws {
    startTunnelCallCount += 1
    startTunnelOptions = options
    status = .connected
  }

  func statusUpdates() -> AsyncStream<NEVPNStatus> {
    AsyncStream { $0.finish() }
  }

  func stopTunnel() {
    stopTunnelCallCount += 1
    status = .disconnected
  }

  @MainActor func stateUpdates() -> AsyncStream<TunnelUpdate> {
    AsyncStream { $0.finish() }
  }

  @MainActor var transport: any IPCTransport { self }

  @MainActor func send(_ message: ProviderMessage) async throws -> Data? {
    sentMessages.append(message)
    return responseData
  }

  func fetchLastDisconnectError(completionHandler: @escaping @Sendable (Error?) -> Void) {
    completionHandler(nil)
  }
}

extension RecordingTunnelSession: IPCTransport {}

@Suite("IPCClient")
@MainActor
struct IPCClientTests {
  @Test("A token start carries the token and optional certificate")
  func tokenStartPayload() throws {
    let session = RecordingTunnelSession(status: .disconnected)
    let reference = Data([0xAA, 0xBB])
    let signInSettings = SignInSettings(
      accountSlug: "acme", authURL: "https://auth.example.com", apiURL: "wss://api.example.com")

    try IPCClient.start(
      session: session,
      token: "the-token",
      signInSettings: signInSettings,
      identityReference: reference
    )

    #expect(session.startTunnelOptions?["authentication"] as? String == "tokenAndCertificate")
    #expect(session.startTunnelOptions?["token"] as? String == "the-token")
    #expect(session.startTunnelOptions?["identityReference"] as? Data == reference)
    let settingsData = try #require(session.startTunnelOptions?["signInSettings"] as? Data)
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
      let changes = AsyncStream<TunnelChange> { stream in
        stream.yield(.refresh)
        stream.yield(.changed)
        stream.yield(.refresh)
        stream.finish()
      }
      var events: [TunnelUpdate] = []
      for await event in transport.updates(on: changes) { events.append(event) }
      #expect(events == Array(repeating: .logStreaming(true), count: 3))
      #expect(
        requests == [
          .getUpdates(includeCurrent: true), .getUpdates(includeCurrent: false),
          .getUpdates(includeCurrent: true),
        ])
    }
  #endif

  @Test("status returns what the extension said")
  func statusReturnsTheExtensionsAnswer() async throws {
    let answer = TunnelStatus.connected(accountSlug: "acme", actorName: "Jane Doe")
    let session = RecordingTunnelSession(
      status: .connected,
      responseData: try PropertyListEncoder().encode(answer)
    )

    let status = try await IPCClient.status(session: session)

    #expect(status == answer)
    #expect(session.sentMessages.count == 1)
    guard case .getStatus = session.sentMessages[0] else {
      Issue.record("Expected a getStatus message")
      return
    }
    #expect(session.startTunnelCallCount == 0)
  }

  @Test("status leaves a stopped tunnel down")
  func statusLeavesStoppedTunnelDown() async throws {
    let session = RecordingTunnelSession(
      status: .disconnected,
      responseData: try PropertyListEncoder().encode(TunnelStatus.disconnected)
    )

    let status = try await IPCClient.status(session: session)

    #expect(status == .disconnected)
    #expect(session.sentMessages.count == 1)
    #expect(session.startTunnelCallCount == 0)
    #expect(session.stopTunnelCallCount == 0)
  }

  @Test("A running tunnel is stopped and reported")
  func stopIfRunningStopsRunningTunnel() async {
    for status in [NEVPNStatus.connected, .connecting, .reasserting] {
      let session = RecordingTunnelSession(status: status)

      let stopped = await IPCClient.stopIfRunning(session: session)

      #expect(stopped)
      #expect(session.stopTunnelCallCount == 1)
    }
  }

  @Test("A tunnel that is already down is left alone")
  func stopIfRunningLeavesStoppedTunnelAlone() async {
    for status in [NEVPNStatus.disconnected, .invalid] {
      let session = RecordingTunnelSession(status: status)

      let stopped = await IPCClient.stopIfRunning(session: session)

      #expect(!stopped)
      #expect(session.stopTunnelCallCount == 0)
    }
  }

  @Test("The CLI requests just the resource list")
  func resourcesOnly() async throws {
    let session = RecordingTunnelSession(
      status: .connected,
      responseData: try PropertyListEncoder().encode(ResourceList.loading))
    let resources = try await IPCClient.resources(session: session)
    #expect(resources == .loading)
    #expect(session.sentMessages.count == 1)
    guard case .getResources? = session.sentMessages.first else {
      Issue.record("Expected a getResources message")
      return
    }
  }

  @Test("Reading resources leaves the tunnel down")
  func resourcesLeaveTunnelDown() async {
    for status in [NEVPNStatus.disconnected, .disconnecting, .invalid] {
      let session = RecordingTunnelSession(status: status)

      _ = try? await IPCClient.resources(session: session)

      #expect(session.startTunnelCallCount == 0)
      #expect(session.stopTunnelCallCount == 0)
    }
  }

  @Test("A running tunnel is left alone")
  func drainLeavesTunnelRunning() async throws {
    for status in [NEVPNStatus.connected, .connecting, .reasserting] {
      let session = RecordingTunnelSession(status: status)

      try await IPCClient.drainFlowLogs(session: session)

      #expect(session.sentMessages.count == 1)
      #expect(session.startTunnelCallCount == 0)
      #expect(session.stopTunnelCallCount == 0)
    }
  }

  @Test("An invalid session is refused rather than started")
  func drainRefusesInvalidSession() async {
    let session = RecordingTunnelSession(status: .invalid)

    await #expect(throws: IPCClient.Error.self) {
      try await IPCClient.drainFlowLogs(session: session)
    }

    #expect(session.startTunnelCallCount == 0)
  }

  @Test("An empty status reply fails after one request")
  func statusDoesNotRetry() async {
    let session = RecordingTunnelSession(status: .disconnected)
    await #expect(throws: IPCClient.Error.self) {
      _ = try await IPCClient.status(session: session)
    }
    #expect(session.sentMessages.count == 1)
  }

  @Test("Draining flow logs leaves a stopped tunnel down")
  func drainLeavesStoppedTunnelDown() async throws {
    let session = RecordingTunnelSession(status: .disconnected)

    try await IPCClient.drainFlowLogs(session: session)

    #expect(session.sentMessages.count == 1)
    #expect(session.startTunnelCallCount == 0)
    #expect(session.stopTunnelCallCount == 0)
  }
}
