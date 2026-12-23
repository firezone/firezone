//
//  FakeMac.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  @preconcurrency import NetworkExtension

  @testable import FirezoneKit

  /// A Mac with one user on the console and the VPN profile installed. The app, the keychain
  /// agent and the extension are the real ones, but share this process.
  ///
  /// The agent is handed the extension's listener. The real one looks it up by its Mach service
  /// name, and both check each other's code signature. Unproven: the agent runs from login to
  /// logout, whether or not the app does.
  @MainActor
  final class FakeMac {
    let connlib = FakeConnlib()
    let notifications = MockSessionNotification(decision: .authorized)
    let tunnel: FakeTunnelSession
    let userKeychain = FakeKeychain()
    let userToken: Token.Location
    let machineToken = Token.Location.system(service: "test", keychain: FakeKeychain())

    private let loginSession = LoginSession()
    private let agents = KeychainAgents(someoneIsOnConsole: { true })
    private let appDefaults = UserDefaults.makeTestDefaults()

    init(machineToken token: String? = nil, connectOnStart: Bool = false) async throws {
      userToken = .user(appGroup: "test.app-group", keychain: userKeychain)
      try Token(token)?.save(to: machineToken)

      let tokenResolver = TokenResolver(keychainAgents: agents.server, machineToken: machineToken)
      let extensionDefaults = UserDefaults.makeTestDefaults()
      tunnel = FakeTunnelSession { [connlib, loginSession] in
        Tunnel(
          connlib: connlib, defaults: extensionDefaults,
          tokenResolver: tokenResolver, observeLogout: loginSession.observeLogout)
      }

      let configuration = Configuration(userDefaults: appDefaults)
      configuration.connectOnStart = connectOnStart
      let manager = FakeTunnelManager(session: tunnel)
      let profile = NETunnelProviderProtocol()
      profile.providerBundleIdentifier = manager.extensionBundleIdentifier
      profile.providerConfiguration = configuration.toProviderConfiguration()
      profile.serverAddress = "Firezone"
      manager.protocolConfiguration = profile
      try await manager.saveToPreferences()

      await agents.newClient(location: userToken).setActive(true)
    }

    /// Ends what would outlive the test.
    func shutDown() {
      tunnel.stopTunnel()
      agents.stop()
    }

    func launchApp() async -> Store {
      let store = Store(
        configuration: Configuration(userDefaults: appDefaults),
        sessionNotification: notifications,
        systemExtensionManager: MockSystemExtensionManager(status: .installed),
        updateChecker: MockUpdateChecker(),
        tunnelManagerFactory: FakeTunnelManagerFactory(session: tunnel),
        x509CertificateSource: .fixed(certificate: nil),
        logDirectory: nil,
        userDefaults: appDefaults,
        tokenLocation: userToken
      )
      await store.start()
      return store
    }

    /// Quits the app. Its `Store` stays in memory, so this waits for it to see the tunnel stop,
    /// unless that uses the machine token, and then cuts it off.
    func quit(_ store: Store) async throws {
      store.stopOnTermination()
      if !store.usesMachineToken {
        try await waitUntil { store.vpnStatus == .disconnected }
      }
      tunnel.endStatusUpdates()
    }

    /// Logs the user out, which also ends the app.
    func logOut() {
      tunnel.endStatusUpdates()
      agents.stop()
      loginSession.end()
    }

    /// Turns the VPN on the way the user does in System Settings, without the app.
    func turnOnVPN() throws {
      if let profile = tunnel.profile { tunnel.saveProfile(profile, isEnabled: true) }
      try tunnel.startTunnel(options: nil)
    }
  }

  /// Imitates `LogoutObserver`, which calls back on the main queue.
  @MainActor
  private final class LoginSession {
    private final class Observation {
      let onLogout: @MainActor () -> Void
      init(_ onLogout: @escaping @MainActor () -> Void) { self.onLogout = onLogout }
    }

    private weak var observation: Observation?

    nonisolated var observeLogout: Tunnel.ObserveLogout {
      { _, onLogout in
        nonisolated(unsafe) let observation = Observation(onLogout)
        MainActor.assumeIsolated { self.observation = observation }
        return observation
      }
    }

    func end() { observation?.onLogout() }
  }

  extension Store {
    /// Signs in with the current settings, as `WebAuthSession` does with the portal's answer.
    func signIn(token: String) async throws {
      try await signIn(token: token, signInSettings: configuration.signInSettings)
    }
  }
#endif
