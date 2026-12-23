//
//  TunnelTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import NetworkExtension
  import Testing

  @testable import FirezoneKit

  /// Starts the tunnel with nobody on the console, so that only the machine token counts.
  @MainActor
  @Suite("Tunnel", .timeLimit(.minutes(1)))
  struct TunnelTests {
    private let connlib = FakeConnlib()
    private let agents = KeychainAgents(someoneIsOnConsole: { false })
    private let machineToken = Token.Location.system(service: "test", keychain: FakeKeychain())
    private let session: FakeTunnelSession

    init() {
      let tokenResolver = TokenResolver(keychainAgents: agents.server, machineToken: machineToken)
      let defaults = UserDefaults.makeTestDefaults()
      session = FakeTunnelSession { [connlib] in
        Tunnel(
          connlib: connlib, defaults: defaults,
          tokenResolver: tokenResolver)
      }
      session.saveProfile(NETunnelProviderProtocol())
    }

    @Test("A start without any token fails and never reaches connlib")
    func startWithoutToken() async throws {
      defer { agents.stop() }

      try session.startTunnel(options: nil)

      try await waitUntil { session.disconnectError != nil }
      #expect(session.disconnectError == .packetTunnelProvider(.credentialNotConfigured))
      #expect(session.status == .disconnected)
      #expect(connlib.sessions.isEmpty)
    }

    @Test("A start is complete once connlib's interface is applied")
    func start() async throws {
      defer { agents.stop() }
      try Token("machine")?.save(to: machineToken)

      try session.startTunnel(options: nil)
      try await waitUntil { !connlib.sessions.isEmpty }
      #expect(session.status == .connecting)
      #expect(session.networkSettings == nil)

      let connection = try await connlib.acceptSession(accountSlug: "acme", actorName: "Jane Doe")

      try await waitUntil { session.status == .connected }
      #expect(connection.config.token == "machine")
      let settings = session.networkSettings as? NEPacketTunnelNetworkSettings
      #expect(settings?.ipv4Settings?.addresses == ["100.64.0.1"])
      try await waitUntil {
        await status() == .connected(accountSlug: "acme", actorName: "Jane Doe")
      }
    }

    @Test("A token the portal rejects is deleted")
    func rejectedToken() async throws {
      defer { agents.stop() }
      try Token("machine")?.save(to: machineToken)
      try session.startTunnel(options: nil)
      let connection = try await connlib.acceptSession()
      try await waitUntil { session.status == .connected }

      connection.emit(
        .disconnected(userMessage: "Sign in again", logMessage: "401", requiresSignIn: true))

      try await waitUntil { session.status == .disconnected }
      try await waitUntil { connection.hasEnded }
      guard case .connlib(.sessionExpired, "Sign in again", _) = session.disconnectError else {
        Issue.record("Expected an expired session")
        return
      }
      #expect(try Token.load(from: machineToken) == nil)
    }

    @Test("A disconnect that needs no new sign-in keeps the token")
    func disconnectKeepsToken() async throws {
      defer { agents.stop() }
      try Token("machine")?.save(to: machineToken)
      try session.startTunnel(options: nil)
      let connection = try await connlib.acceptSession()
      try await waitUntil { session.status == .connected }

      connection.emit(
        .disconnected(userMessage: "The portal hung up", logMessage: "", requiresSignIn: false))

      try await waitUntil { session.status == .disconnected }
      #expect(try Token.load(from: machineToken) != nil)
    }

    @Test("A cycle start wakes the extension without starting a tunnel")
    func cycleStart() async throws {
      defer { agents.stop() }
      try Token("machine")?.save(to: machineToken)

      try session.startTunnel(options: ["cycleStart": true as NSObject])

      try await waitUntil { session.status == .connected }
      #expect(await status() == .disconnected)
      #expect(connlib.sessions.isEmpty)
    }

    @Test("The extension answers without a tunnel")
    func messageWithoutTunnel() async throws {
      defer { agents.stop() }

      #expect(await status() == .disconnected)
      #expect(session.status == .disconnected)
      #expect(connlib.sessions.isEmpty)
    }

    private func status() async -> TunnelStatus? {
      try? await IPCClient.status(session: session, wakeIfStopped: false)
    }
  }
#endif
