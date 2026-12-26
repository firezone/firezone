//
//  StoreSessionTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import NetworkExtension
  import Testing

  @testable import FirezoneKit

  /// Runs a session through the real `Store` against the mocked extension, entered the way
  /// a user enters it: the app starts, they sign in, what the tunnel reports arrives, they
  /// act on it, and the session ends. The only thing standing in for production is the
  /// extension. What the mock reports has to come out of the store, and what the store
  /// does has to reach the mock.
  ///
  /// Serialised because every `Store` loads into the process-wide `Configuration`.
  @MainActor
  @Suite("Store session", .serialized)
  struct StoreSessionTests {
    private static let token = "stored-token"

    // The deployment the screenshot fixtures describe, so the galleries and these tests
    // tell one story.
    private static let engineeringWiki = Resource(
      id: "0854dca1-2c5b-468a-be85-0eec2f02a211",
      name: "Engineering wiki",
      address: "wiki.example.com",
      addressDescription: "https://wiki.example.com",
      status: .online,
      sites: [Site(id: "917e9354-26b3-4704-867c-f84c8688d269", name: "Sydney Office")],
      type: .dns
    )

    @Test("signing in saves the token and starts the tunnel without it")
    func signingInSavesTheTokenAndStartsTheTunnel() async throws {
      let app = try await signedOut()

      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)

      let start = try #require(app.tunnel.starts.last)
      #expect(start["authentication"] as? String == "tokenAndCertificate")
      #expect(start["token"] == nil)
      #expect(try savedToken(app.tunnel)?.description == Self.token)
      try await waitUntil { app.store.vpnStatus == .connected }
    }

    @Test("connect on start starts the tunnel without a token of a signed-in user")
    func connectOnStartStartsTheTunnelWithoutAToken() async throws {
      // Set before the mock, which copies it into the VPN profile the store loads on start.
      let configuration = Configuration(userDefaults: UserDefaults.makeTestDefaults())
      configuration.connectOnStart = true
      let store = Store.mock(scenario: .named("welcome"), configuration: configuration)

      await store.start()

      let tunnel = try #require(try store.requireTunnelController().session() as? MockTunnelSession)
      let start = try #require(tunnel.starts.last)
      #expect(start["token"] == nil)
      #expect(try savedToken(tunnel) == nil)
      #expect(tunnel.status == .connected)
    }

    @Test("a token the keychain refuses fails the sign-in without starting the tunnel")
    func aTokenTheKeychainRefusesFailsTheSignIn() async throws {
      let app = try await signedOut()
      app.tunnel.keychain.failAdding(with: errSecNotAvailable)
      let startsBefore = app.tunnel.starts.count

      await #expect(throws: Token.SaveError.self) {
        try await app.store.signIn(
          token: Self.token, signInSettings: app.store.configuration.signInSettings)
      }

      #expect(app.tunnel.starts.count == startsBefore)
      #expect(app.store.configuration.signedInWith == nil)
    }

    @Test(
      "sign-in uses its captured settings while saved edits remain available for the next sign-in")
    func signingInUsesCapturedSettings() async throws {
      let app = try await signedOut()
      let configuration = app.store.configuration
      let captured = configuration.signInSettings
      configuration.authURL = "https://next.example.com"
      configuration.apiURL = "wss://next.example.com"
      configuration.accountSlug = "next-account"

      try await app.store.signIn(token: Self.token, signInSettings: captured)

      #expect(try savedToken(app.tunnel)?.signInSettings == captured)
      #expect(configuration.signedInWith == captured)
      #expect(configuration.signInSettings.apiURL == "wss://next.example.com")
      #expect(
        configuration.toProviderConfiguration()[Configuration.Keys.apiURL]
          == "wss://next.example.com")
    }

    @Test("resources reach the store")
    func resourcesReachTheStore() async throws {
      let app = try await signedOut()
      app.tunnel.resources = [Self.engineeringWiki]

      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)

      try await waitUntil { app.store.resourceList.asArray() == [Self.engineeringWiki] }
    }

    @Test(
      "the portal account does not overwrite the configured slug",
      arguments: ["", "configured-account"])
    func portalAccountDoesNotOverwriteConfiguredSlug(configuredSlug: String) async throws {
      let app = try await signedOut()
      app.store.configuration.accountSlug = configuredSlug
      app.tunnel.actorName = "Jane Doe"
      app.tunnel.accountSlug = "acme-corp"

      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)

      try await waitUntil { app.store.actorName == "Jane Doe" }
      #expect(app.store.sessionHeading == "Signed in as Jane Doe")
      #expect(app.store.configuration.accountSlug == configuredSlug)
    }

    @Test("a resource update after the session is up reaches the store")
    func aLaterResourceUpdateReachesTheStore() async throws {
      let app = try await signedOut()
      app.tunnel.resources = []
      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)
      try await waitUntil {
        if case .loaded = app.store.resourceList { return true }
        return false
      }

      app.tunnel.resources = [Self.engineeringWiki]

      try await waitUntil { app.store.resourceList.asArray() == [Self.engineeringWiki] }
    }

    @Test("a VPN configuration that is removed while running can be installed again")
    func aRemovedConfigurationCanBeInstalledAgain() async throws {
      let app = try await signedOut()

      app.tunnel.removeConfiguration()
      try await waitUntil { app.store.tunnelController == nil }

      // The mock keeps reporting `.invalid` here, like a configuration macOS is still
      // registering.
      try await app.store.installVPNConfiguration()
      #expect(app.store.tunnelController != nil)

      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)
      try await waitUntil { app.store.vpnStatus == .connected }
    }

    @Test(
      "launching only asks for notifications once setup is complete and they are undecided",
      arguments: [
        ("grant-vpn", false), ("grant-notifications", false),
        ("skipped-notifications", true), ("welcome", false),
      ])
    func launchAsksForNotifications(scenario: String, asks: Bool) async throws {
      let store = Store.mock(scenario: .named(scenario))
      await store.start()

      let notifications = try #require(store.sessionNotification as? MockSessionNotification)
      #expect(notifications.askedForPermission == asks)
    }

    @Test("enabling the Internet Resource reaches the tunnel")
    func enablingTheInternetResourceReachesTheTunnel() async throws {
      let app = try await signedOut()
      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)
      try await waitUntil { app.store.vpnStatus == .connected }
      // The setting is process-wide, so leave it the way the next test expects it.
      defer { app.store.configuration.internetResourceEnabled = false }

      app.store.configuration.internetResourceEnabled = true

      try await waitUntil {
        app.tunnel.messages.contains {
          if case .setInternetResourceEnabled(true) = $0 { return true }
          return false
        }
      }
    }

    @Test("quitting stops the user's tunnel but not one on the machine token")
    func quittingLeavesTheMachinesTunnelUp() async throws {
      let app = try await signedOut()
      app.tunnel.usesMachineToken = true
      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)
      try await waitUntil { app.store.usesMachineToken }

      app.store.stopOnTermination()
      #expect(app.tunnel.status == .connected)

      app.tunnel.usesMachineToken = false
      try await waitUntil { !app.store.usesMachineToken }

      app.store.stopOnTermination()
      #expect(app.tunnel.status == .disconnected)
    }

    @Test("a new log filter reaches the tunnel")
    func aNewLogFilterReachesTheTunnel() async throws {
      let app = try await signedOut()
      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)
      try await waitUntil { app.store.vpnStatus == .connected }
      // The setting is process-wide, so leave it the way the next test expects it.
      let logFilter = app.store.configuration.logFilter
      defer { app.store.configuration.logFilter = logFilter }

      app.store.configuration.logFilter = "trace"

      try await waitUntil {
        app.tunnel.messages.contains {
          if case .setLogFilter("trace") = $0 { return true }
          return false
        }
      }
    }

    @Test("an unreachable resource is reported by name")
    func anUnreachableResourceIsReported() async throws {
      let app = try await signedOut()
      app.tunnel.resources = [Self.engineeringWiki]
      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)
      try await waitUntil { app.store.resourceList.asArray() == [Self.engineeringWiki] }

      app.tunnel.notifications = [
        UnreachableResource(resourceId: Self.engineeringWiki.id, reason: .offline)
      ]

      try await waitUntil {
        app.notifications.shown.contains {
          if case .resource(let title, _) = $0 {
            return title == "Failed to connect to 'Engineering wiki'"
          }
          return false
        }
      }
    }

    @Test("a disconnect says why and clears the session")
    func aDisconnectSaysWhyAndClearsTheSession() async throws {
      let app = try await signedOut()
      app.tunnel.resources = [Self.engineeringWiki]
      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)
      try await waitUntil { app.store.resourceList.asArray() == [Self.engineeringWiki] }

      app.tunnel.disconnect(with: Connlib.Error.disconnected("the portal hung up"))

      try await waitUntil {
        app.notifications.shown.contains(.disconnected("the portal hung up", requiresSignIn: false))
      }
      #expect(app.store.vpnStatus == .disconnected)
      #expect(app.store.resourceList.asArray().isEmpty)
    }

    @Test("a disconnect that requires signing in again says so")
    func aDisconnectThatRequiresSigningInAgainSaysSo() async throws {
      let app = try await signedOut()
      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)
      try await waitUntil { app.store.vpnStatus == .connected }

      app.tunnel.disconnect(with: Connlib.Error.sessionExpired("your session expired"))

      try await waitUntil {
        app.notifications.shown.contains(
          .disconnected("your session expired", requiresSignIn: true))
      }
      #expect(app.store.vpnStatus == .disconnected)
    }

    @Test("a tunnel that fails to come up reports the failure")
    func aTunnelThatFailsToComeUpReportsTheFailure() async throws {
      let app = try await signedOut()
      app.tunnel.startFailure = Connlib.Error.disconnected("connlib failed to start")

      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)

      try await waitUntil {
        app.notifications.shown.contains(
          .disconnected("connlib failed to start", requiresSignIn: false))
      }
      #expect(app.store.vpnStatus == .disconnected)
    }

    @Test("a sign-in that macOS fails to start says so")
    func aSignInMacOSFailsToStartSaysSo() async throws {
      let app = try await signedOut()
      app.tunnel.startFailure = NSError(domain: NEVPNConnectionErrorDomain, code: 12)

      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)

      try await waitUntil {
        if case .disconnected(_, requiresSignIn: false) = app.notifications.shown.last {
          return true
        }
        return false
      }
    }

    @Test("losing the network shows nothing")
    func losingTheNetworkShowsNothing() async throws {
      let app = try await signedOut()
      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)
      try await waitUntil { app.store.vpnStatus == .connected }

      app.tunnel.disconnect(
        with: NSError(
          domain: NEVPNConnectionErrorDomain,
          code: NEVPNConnectionError.noNetworkAvailable.rawValue))

      try await waitUntil { app.store.vpnStatus == .disconnected }
      #expect(app.notifications.shown.isEmpty)
    }

    @Test("a disconnect connlib did not word shows nothing")
    func aDisconnectConnlibDidNotWordShowsNothing() async throws {
      let app = try await signedOut()
      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)
      try await waitUntil { app.store.vpnStatus == .connected }

      app.tunnel.disconnect(with: PacketTunnelProviderError.providerConfigurationIsInvalid)

      try await waitUntil { app.store.vpnStatus == .disconnected }
      #expect(app.notifications.shown.isEmpty)
    }

    @Test("signing out tells the tunnel and stops it without an alert")
    func signingOutTellsTheTunnelAndStopsIt() async throws {
      let app = try await signedOut()
      try await app.store.signIn(
        token: Self.token, signInSettings: app.store.configuration.signInSettings)
      try await waitUntil { app.store.vpnStatus == .connected }

      try await app.store.signOut()

      let toldTheTunnel = app.tunnel.messages.contains {
        if case .signOut = $0 { return true }
        return false
      }
      #expect(toldTheTunnel)
      #expect(try savedToken(app.tunnel) == nil)
      try await waitUntil { app.store.vpnStatus == .disconnected }
      #expect(app.notifications.shown.isEmpty)
    }

    private func savedToken(_ tunnel: MockTunnelSession) throws -> Token? {
      try Token.load(from: tunnel.tokenLocation)
    }

    private struct App {
      let store: Store
      let tunnel: MockTunnelSession
      let notifications: MockSessionNotification
    }

    /// The app as a signed-out user finds it: started, with a VPN configuration and an
    /// installed extension, and nothing running.
    private func signedOut() async throws -> App {
      let store = Store.mock(scenario: .named("welcome"))
      await store.start()

      return App(
        store: store,
        tunnel: try #require(try store.requireTunnelController().session() as? MockTunnelSession),
        notifications: try #require(store.sessionNotification as? MockSessionNotification)
      )
    }
  }
#endif
