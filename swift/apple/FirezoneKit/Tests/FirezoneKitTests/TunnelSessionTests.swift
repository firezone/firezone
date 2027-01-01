//
//  TunnelSessionTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
import NetworkExtension
import Testing

@testable import FirezoneKit

@Suite("Tunnel session")
@MainActor
struct TunnelSessionTests {
  @Test("A start carries the optional certificate and no token")
  func startPayload() throws {
    let session = RecordingTunnelSession(status: .disconnected)
    let reference = Data([0xAA, 0xBB])

    try makeController(session).start(identityReference: reference)

    #expect(session.startTunnelOptions?["authentication"] as? String == "tokenAndCertificate")
    #expect(session.startTunnelOptions?["identityReference"] as? Data == reference)
    #expect(session.startTunnelOptions?["token"] == nil)
  }

  @Test("Polling decodes state and notifications from one response")
  func pollUpdates() async throws {
    let previousHash = Data([0x01, 0x02])
    let stateChange = try #require(
      try Connlib.State.makeIfChanged(
        resources: nil,
        isLogStreamingActive: false,
        comparedTo: previousHash
      )
    )
    let response = StatePollResponse(
      stateChange: stateChange,
      notifications: [UnreachableResource(resourceId: "resource-1", reason: .offline)]
    )
    let session = RecordingTunnelSession(
      status: .connected,
      responseData: try PropertyListEncoder().encode(response)
    )

    let decoded = try await makeController(session).pollUpdates(currentHash: previousHash)

    #expect(decoded.stateHash == stateChange.hash)
    #expect(decoded.notifications == response.notifications)
    #expect(session.sentMessages.count == 1)
    guard case .pollUpdates(let request) = session.sentMessages[0] else {
      Issue.record("Expected a pollUpdates message")
      return
    }
    #expect(request.stateHash == previousHash)
  }

  @Test("status returns what the extension said")
  func statusReturnsTheExtensionsAnswer() async throws {
    let answer = TunnelStatus.connected(accountSlug: "acme", actorName: "Jane Doe")
    let session = RecordingTunnelSession(
      status: .connected,
      responseData: try PropertyListEncoder().encode(answer)
    )

    let status = try await makeController(session).status()

    #expect(status == answer)
    #expect(session.sentMessages.count == 1)
    guard case .getStatus = session.sentMessages[0] else {
      Issue.record("Expected a getStatus message")
      return
    }
    #expect(session.startTunnelCallCount == 0)
  }

  @Test("status wakes a stopped tunnel for its answer and stops it again")
  func statusCycleStartsAStoppedTunnel() async throws {
    let session = RecordingTunnelSession(
      status: .disconnected,
      responseData: try PropertyListEncoder().encode(TunnelStatus.disconnected)
    )

    let status = try await makeController(session).status()

    #expect(status == .disconnected)
    #expect(session.startTunnelCallCount == 1)
    #expect(session.startTunnelOptions?["cycleStart"] as? Bool == true)
    #expect(session.stopTunnelCallCount == 1)
  }

  @Test("A tunnel woken for a message is down again once the answer is returned")
  func waitsForTheStopOfAWokenTunnel() async throws {
    let session = RecordingTunnelSession(status: .disconnected, stopTakes: .milliseconds(50))

    try await makeController(session).drainFlowLogs()

    #expect(session.stopTunnelCallCount == 1)
    #expect(session.status == .disconnected)
  }

  @Test("A running tunnel is stopped and reported")
  func stopIfRunningStopsRunningTunnel() async throws {
    for status in [NEVPNStatus.connected, .connecting, .reasserting] {
      let session = RecordingTunnelSession(status: status)

      let stopped = try await makeController(session).stopIfRunning()

      #expect(stopped)
      #expect(session.stopTunnelCallCount == 1)
    }
  }

  @Test("A tunnel that is already down is left alone")
  func stopIfRunningLeavesStoppedTunnelAlone() async throws {
    for status in [NEVPNStatus.disconnected, .invalid] {
      let session = RecordingTunnelSession(status: status)

      let stopped = try await makeController(session).stopIfRunning()

      #expect(!stopped)
      #expect(session.stopTunnelCallCount == 0)
    }
  }

  @Test("Polling never starts a stopped tunnel")
  func pollUpdatesDoesNotCycleStart() async {
    for status in [NEVPNStatus.disconnected, .disconnecting, .invalid] {
      let session = RecordingTunnelSession(status: status)

      _ = try? await makeController(session).pollUpdates(currentHash: Data())

      #expect(session.startTunnelCallCount == 0)
      #expect(session.stopTunnelCallCount == 0)
    }
  }

  @Test("A running tunnel is left alone")
  func drainDoesNotCycleRunningTunnel() async throws {
    for status in [NEVPNStatus.connected, .connecting, .reasserting] {
      let session = RecordingTunnelSession(status: status)

      try await makeController(session).drainFlowLogs()

      #expect(session.sentMessages.count == 1)
      #expect(session.startTunnelCallCount == 0)
      #expect(session.stopTunnelCallCount == 0)
    }
  }

  @Test("An invalid session is refused rather than started")
  func drainRefusesInvalidSession() async {
    let session = RecordingTunnelSession(status: .invalid)

    await #expect(throws: TunnelController.Error.self) {
      try await makeController(session).drainFlowLogs()
    }

    #expect(session.startTunnelCallCount == 0)
  }

  @Test("A tunnel without a session is not running and cannot be used")
  func missingSession() async {
    let tunnelController = makeController(nil)

    #expect(tunnelController.vpnStatus == .invalid)
    #expect(!tunnelController.isRunning)
    #expect(throws: TunnelController.Error.self) { try tunnelController.start() }
    await #expect(throws: TunnelController.Error.self) {
      try await tunnelController.drainFlowLogs()
    }
  }

  #if os(macOS)
    @Test("A stopped tunnel is cycle-started and stopped again")
    func drainCycleStartsStoppedTunnel() async throws {
      let session = RecordingTunnelSession(status: .disconnected)

      try await makeController(session).drainFlowLogs()

      #expect(session.sentMessages.count == 1)
      #expect(session.startTunnelCallCount == 1)
      #expect(session.stopTunnelCallCount == 1)
    }
  #endif
}

@MainActor
private func makeController(_ session: (any TunnelProviderSession)?) -> TunnelController {
  TunnelController(from: SessionOnlyManager(tunnelSession: session))
}

/// A VPN configuration of which only the session matters.
@MainActor
private final class SessionOnlyManager: TunnelProviderManager {
  let tunnelSession: (any TunnelProviderSession)?
  var isEnabled = true
  var localizedDescription: String?
  var protocolConfiguration: NEVPNProtocol?
  let extensionBundleIdentifier = "dev.firezone.firezone.network-extension"

  init(tunnelSession: (any TunnelProviderSession)?) {
    self.tunnelSession = tunnelSession
  }

  func saveToPreferences() async throws {}
  func loadFromPreferences() async throws {}
}

// `@unchecked Sendable`: `TunnelController` and these tests are `@MainActor`, so all access is too.
private final class RecordingTunnelSession: TunnelProviderSession, @unchecked Sendable {
  private(set) var status: NEVPNStatus

  private(set) var startTunnelCallCount = 0
  private(set) var stopTunnelCallCount = 0
  private(set) var sentMessages: [ProviderMessage] = []
  private let responseData: Data?
  private let stopTakes: Duration?

  init(status: NEVPNStatus, responseData: Data? = nil, stopTakes: Duration? = nil) {
    self.status = status
    self.responseData = responseData
    self.stopTakes = stopTakes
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
    guard let stopTakes else {
      status = .disconnected
      return
    }

    Task { @MainActor in
      try? await Task.sleep(for: stopTakes)
      status = .disconnected
    }
  }

  func sendProviderMessage(_ messageData: Data, responseHandler: ((Data?) -> Void)?) throws {
    sentMessages.append(try PropertyListDecoder().decode(ProviderMessage.self, from: messageData))
    responseHandler?(responseData)
  }

  func fetchLastDisconnectError(completionHandler: @escaping @Sendable (Error?) -> Void) {
    completionHandler(nil)
  }
}
