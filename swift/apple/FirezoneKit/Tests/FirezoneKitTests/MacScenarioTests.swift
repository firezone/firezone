//
//  MacScenarioTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import NetworkExtension
  import Testing

  @testable import FirezoneKit

  /// Where a token comes from and goes to across the app, the keychain agent and the tunnel.
  @MainActor
  @Suite("Mac scenarios", .timeLimit(.minutes(1)))
  struct MacScenarioTests {
    @Test("After signing in, the VPN can be turned on again without the app")
    func turnedOnAfterQuitting() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let app = await mac.launchApp()
      try await app.signIn(token: "user")
      try await mac.connlib.acceptSession()
      try await waitUntil { app.vpnStatus == .connected }

      try await mac.quit(app)
      #expect(mac.tunnel.status == .disconnected)

      try mac.turnOnVPN()

      let session = try await mac.connlib.acceptSession()
      try await waitUntil { mac.tunnel.status == .connected }
      #expect(session.config.token == "user")
    }

    @Test("The machine token serves whoever has not signed in and outlives the app")
    func machineToken() async throws {
      let mac = try await FakeMac(machineToken: "machine", connectOnStart: true)
      defer { mac.shutDown() }

      let app = await mac.launchApp()
      let session = try await mac.connlib.acceptSession()
      try await waitUntil { app.usesMachineToken }
      #expect(session.config.token == "machine")

      try await mac.quit(app)
      #expect(mac.tunnel.status == .connected)
      #expect(!session.hasEnded)
    }

    @Test("A signed-in user's token wins over the machine token")
    func userTokenWins() async throws {
      let mac = try await FakeMac(machineToken: "machine")
      defer { mac.shutDown() }
      let app = await mac.launchApp()

      try await app.signIn(token: "user")

      let session = try await mac.connlib.acceptSession(actorName: "Jane Doe")
      try await waitUntil { app.actorName == "Jane Doe" }
      #expect(session.config.token == "user")
      #expect(!app.usesMachineToken)
    }

    @Test("Logging out ends the user's session, although the app does not stop it")
    func loggingOut() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let app = await mac.launchApp()
      try await app.signIn(token: "user")
      let session = try await mac.connlib.acceptSession()
      try await waitUntil { app.vpnStatus == .connected }

      mac.logOut()

      try await waitUntil { mac.tunnel.status == .disconnected }
      #expect(session.hasEnded)
      #expect(mac.tunnel.disconnectError == nil)
      #expect(try Token.load(from: mac.userToken) != nil)
    }

    @Test("Connecting on start without any token stays disconnected and says nothing")
    func connectOnStartWithoutToken() async throws {
      let mac = try await FakeMac(connectOnStart: true)
      defer { mac.shutDown() }

      let app = await mac.launchApp()

      try await waitUntil { mac.tunnel.disconnectError != nil }
      #expect(mac.tunnel.disconnectError == .packetTunnelProvider(.credentialNotConfigured))
      try await waitUntil { app.vpnStatus == .disconnected }
      #expect(mac.connlib.sessions.isEmpty)
      #expect(mac.notifications.shown.isEmpty)
    }

    @Test("Connecting on start uses the token of the last sign-in")
    func connectOnStartWithToken() async throws {
      let mac = try await FakeMac(connectOnStart: true)
      defer { mac.shutDown() }
      try Token("user")?.save(to: mac.userToken)

      let app = await mac.launchApp()

      let session = try await mac.connlib.acceptSession()
      try await waitUntil { app.vpnStatus == .connected }
      #expect(session.config.token == "user")
    }

    @Test("A user token the portal rejects is deleted, and the machine token is not")
    func rejectedUserToken() async throws {
      let mac = try await FakeMac(machineToken: "machine")
      defer { mac.shutDown() }
      let app = await mac.launchApp()
      try await app.signIn(token: "user")
      let session = try await mac.connlib.acceptSession()
      try await waitUntil { app.vpnStatus == .connected }

      session.emit(
        .disconnected(
          userMessage: "Your session expired", logMessage: "401", requiresSignIn: true))

      try await waitUntil {
        mac.notifications.shown == [.disconnected("Your session expired", requiresSignIn: true)]
      }
      #expect(app.vpnStatus == .disconnected)
      #expect(try Token.load(from: mac.userToken) == nil)
      #expect(try Token.load(from: mac.machineToken) != nil)
    }

    @Test("Signing out ends the session for good, without an alert")
    func signingOut() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let app = await mac.launchApp()
      try await app.signIn(token: "user")
      let session = try await mac.connlib.acceptSession()
      try await waitUntil { app.vpnStatus == .connected }

      try await app.signOut()

      try await waitUntil { app.vpnStatus == .disconnected }
      #expect(session.hasEnded)
      #expect(try Token.load(from: mac.userToken) == nil)
      #expect(app.configuration.signedInWith == nil)
      // On iOS, the tunnel then deletes the token that older versions kept.
      let toldTheTunnel = mac.tunnel.messages.contains {
        if case .signOut = $0 { return true }
        return false
      }
      #expect(toldTheTunnel)

      try mac.turnOnVPN()

      try await waitUntil { mac.tunnel.disconnectError != nil }
      #expect(mac.connlib.sessions.count == 1)
      #expect(mac.notifications.shown.isEmpty)
    }
  }
#endif
