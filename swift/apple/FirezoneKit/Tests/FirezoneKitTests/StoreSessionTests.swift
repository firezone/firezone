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

      let tunnel = try #require(try store.manager().session() as? MockTunnelSession)
      let start = try #require(tunnel.starts.last)
      #expect(start["token"] == nil)
      #expect(try savedToken(tunnel) == nil)
      #expect(tunnel.status == .connected)
    }

    @Test("a token the keychain refuses fails the sign-in without starting the tunnel")
    func aTokenTheKeychainRefusesFailsTheSignIn() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let store = await mac.launchApp()
      mac.userKeychain.failAdding(with: errSecNotAvailable)

      await #expect(throws: Token.SaveError.self) { try await store.signIn(token: "user") }

      #expect(mac.tunnel.status == .disconnected)
      #expect(mac.connlib.sessions.isEmpty)
      #expect(store.configuration.signedInWith == nil)
    }

    @Test(
      "sign-in uses its captured settings while saved edits remain available for the next sign-in")
    func signingInUsesCapturedSettings() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let store = await mac.launchApp()
      let configuration = store.configuration
      let captured = configuration.signInSettings
      configuration.authURL = "https://next.example.com"
      configuration.apiURL = "wss://next.example.com"
      configuration.accountSlug = "next-account"

      try await store.signIn(token: "user", signInSettings: captured)

      let session = try await mac.connlib.acceptSession()
      #expect(session.config.apiURL == captured.apiURL)
      #expect(configuration.signedInWith == captured)
      #expect(configuration.signInSettings.apiURL == "wss://next.example.com")
      #expect(
        mac.tunnel.profile?.providerConfiguration?[Configuration.Keys.apiURL] as? String
          == "wss://next.example.com")
    }

    @Test(
      "the portal account does not overwrite the configured slug",
      arguments: ["", "configured-account"])
    func portalAccountDoesNotOverwriteConfiguredSlug(configuredSlug: String) async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let store = await mac.launchApp()
      store.configuration.accountSlug = configuredSlug

      try await store.signIn(token: "user")
      try await mac.connlib.acceptSession(accountSlug: "acme-corp", actorName: "Jane Doe")

      try await waitUntil { store.actorName == "Jane Doe" }
      #expect(store.sessionHeading == "Signed in as Jane Doe")
      #expect(store.configuration.accountSlug == configuredSlug)
    }

    @Test("resources and later updates to them reach the store")
    func resourcesReachTheStore() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let store = await mac.launchApp()
      try await store.signIn(token: "user")
      let session = try await mac.connlib.acceptSession(resources: [])
      try await waitUntil {
        if case .loaded = store.resourceList { return true }
        return false
      }

      session.emit(.resourcesUpdated([Self.engineeringWiki]))

      try await waitUntil { store.resourceList.asArray() == [Self.engineeringWiki] }
    }

    @Test("a VPN configuration that is removed while running can be installed again")
    func aRemovedConfigurationCanBeInstalledAgain() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let store = try await signedIn(mac)

      mac.tunnel.removeProfile()
      try await waitUntil { store.vpnConfigurationManager == nil }

      try await store.installVPNConfiguration()
      try await store.signIn(token: "user")
      try await mac.connlib.acceptSession()
      try await waitUntil { store.vpnStatus == .connected }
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

    @Test("enabling the Internet Resource reaches connlib")
    func enablingTheInternetResourceReachesConnlib() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let store = try await signedIn(mac)

      store.configuration.internetResourceEnabled = true

      try await waitUntil {
        mac.connlib.sessions.last?.commands.contains(.setInternetResourceState(true)) == true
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
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let store = try await signedIn(mac)

      store.configuration.logFilter = "trace"

      try await waitUntil {
        mac.tunnel.messages.contains {
          if case .setLogFilter("trace") = $0 { return true }
          return false
        }
      }
    }

    @Test("an unreachable resource is reported by name")
    func anUnreachableResourceIsReported() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let store = try await signedIn(mac, resources: [Self.engineeringWiki])
      try await waitUntil { store.resourceList.asArray() == [Self.engineeringWiki] }

      mac.connlib.sessions.last?.emit(.allGatewaysOffline(resourceId: Self.engineeringWiki.id))

      try await waitUntil {
        mac.notifications.shown.contains {
          if case .resource(let title, _) = $0 {
            return title == "Failed to connect to 'Engineering wiki'"
          }
          return false
        }
      }
    }

    @Test("a disconnect says why and clears the session")
    func aDisconnectSaysWhyAndClearsTheSession() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let store = try await signedIn(mac, resources: [Self.engineeringWiki])
      try await waitUntil { store.resourceList.asArray() == [Self.engineeringWiki] }

      mac.connlib.sessions.last?.emit(Self.disconnected(because: "the portal hung up"))

      try await waitUntil {
        mac.notifications.shown == [.disconnected("the portal hung up", requiresSignIn: false)]
      }
      #expect(store.vpnStatus == .disconnected)
      #expect(store.resourceList.asArray().isEmpty)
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

    @Test("a disconnect before the tunnel is up says why")
    func aDisconnectBeforeTheTunnelIsUpSaysWhy() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let store = await mac.launchApp()
      try await store.signIn(token: "user")
      try await waitUntil { !mac.connlib.sessions.isEmpty }

      mac.connlib.sessions.last?.emit(Self.disconnected(because: "the account is disabled"))

      try await waitUntil {
        mac.notifications.shown == [.disconnected("the account is disabled", requiresSignIn: false)]
      }
      #expect(store.vpnStatus == .disconnected)
    }

    @Test("a sign-in that fails for an unknown reason says so")
    func aSignInThatFailsForAnUnknownReasonSaysSo() async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let store = await mac.launchApp()
      mac.connlib.failConnecting(with: CocoaError(.featureUnsupported))

      try await store.signIn(token: "user")

      try await waitUntil {
        if case .disconnected(_, requiresSignIn: false) = mac.notifications.shown.last {
          return true
        }
        return false
      }
    }

    @Test(
      "a failure that the user can do nothing about shows nothing",
      arguments: [
        PacketTunnelProviderError.providerConfigurationIsInvalid,
        NSError(
          domain: NEVPNConnectionErrorDomain,
          code: NEVPNConnectionError.noNetworkAvailable.rawValue),
      ] as [any Error])
    func aFailureTheUserCanDoNothingAboutShowsNothing(error: any Error) async throws {
      let mac = try await FakeMac()
      defer { mac.shutDown() }
      let store = try await signedIn(mac)

      mac.tunnel.cancelTunnelWithError(error)

      try await waitUntil { store.vpnStatus == .disconnected }
      #expect(mac.notifications.shown.isEmpty)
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

    private static func disconnected(because reason: String) -> Connlib.Event {
      .disconnected(userMessage: reason, logMessage: reason, requiresSignIn: false)
    }

    /// The app with a session that connlib and the portal have brought up.
    private func signedIn(_ mac: FakeMac, resources: [Resource] = []) async throws -> Store {
      let store = await mac.launchApp()
      try await store.signIn(token: "user")
      try await mac.connlib.acceptSession(resources: resources)
      try await waitUntil { store.vpnStatus == .connected }
      return store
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
        tunnel: try #require(try store.manager().session() as? MockTunnelSession),
        notifications: try #require(store.sessionNotification as? MockSessionNotification)
      )
    }
  }
#endif
