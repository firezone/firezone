//
//  ConnectCommand.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import ArgumentParser
import FirezoneKit
import Foundation
import NetworkExtension

extension FirezoneCLI {
  struct Connect: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "connect",
      abstract: "Bring the tunnel up.",
      discussion: """
        Returns once the tunnel is up and leaves it running, since the tunnel lives in \
        the system extension rather than in this process. Use `disconnect` to stop it.
        """
    )

    @Option(name: .long, help: ArgumentHelp("Auth base URL.", visibility: .hidden))
    var authBaseUrl: String?

    @Flag(name: .long, help: "Stay in the foreground and stop the tunnel on exit.")
    var foreground = false

    @Flag(
      name: .long,
      help: """
        Save the supplied token for the whole Mac instead of the current user, so that the \
        tunnel stays up when users log out. Requires root.
        """)
    var machine = false

    @OptionGroup var global: GlobalOptions

    @MainActor
    mutating func run() async throws {
      Log.useCLIOutput(debug: global.debug)

      let machineToken = try machine ? Self.machineToken() : nil

      if foreground {
        // Supervising ties the tunnel's lifetime to ours, so the menu bar app should stay
        // closed for as long as we run. The helper that keeps it alive watches for this,
        // and would otherwise open the app the moment we stop, since we share its bundle
        // identifier. The app marks itself again the next time someone launches it. A
        // one-shot connect is over in seconds, so it leaves the sentinel alone.
        SharedAccess.clearAppRunning()
      }

      // Only what was actually asked for. The VPN profile is shared with the app, so
      // anything left unset here keeps the value the app stored.
      let logFilter = Self.setting(nil, "FIREZONE_LOG_FILTER")

      // Only used to build the sign-in URL, never written to the profile.
      let authBaseURLOverride = Self.setting(authBaseUrl, "FIREZONE_AUTH_BASE_URL")

      try await SystemExtension.requireInstalled()

      let tunnel =
        if let machineToken {
          try await startTunnel(machineToken: machineToken)
        } else {
          try await startTunnel(overrides: ProviderOverrides(logFilter: logFilter))
        }

      // Fall back to what the app is configured with, so a self-hosted deployment
      // doesn't point someone at the public portal to fetch a token.
      let watcher = TunnelWatcher(
        session: tunnel.session,
        signInInstructions: SignIn.instructions(
          authBaseURL: authBaseURLOverride ?? tunnel.signIn.authURL,
          accountSlug: tunnel.signIn.accountSlug
        )
      )

      guard foreground else {
        try await watcher.waitUntilConnected()
        return
      }

      try await TunnelSupervisor(watcher: watcher).run()
    }

    /// Command-line flag, then environment variable, then nothing.
    private static func setting(_ flag: String?, _ variable: String) -> String? {
      flag ?? ProcessInfo.processInfo.environment[variable]
    }

    /// Piped in beats the environment.
    private static func suppliedToken() -> Token? {
      SignIn.pipedToken()
        ?? ProcessInfo.processInfo.environment["FIREZONE_TOKEN"].flatMap(Token.init)
    }

    /// The signed-in user's own token is never used: everyone on the Mac would connect as them.
    private static func machineToken() throws -> Token {
      guard geteuid() == 0 else {
        throw CLIError("--machine applies to everyone on this Mac. Run it with sudo.")
      }
      guard let token = suppliedToken() else {
        throw CLIError(
          "--machine needs a token, for example: sudo firezone connect --machine < token")
      }
      return token
    }

    /// Only uses an existing VPN configuration: creating and changing it is left to the app
    /// and to commands that run as the user.
    @MainActor
    private func startTunnel(
      machineToken: Token
    ) async throws -> (session: any TunnelSessionProtocol, signIn: SignInSettings) {
      let factory = NETunnelProviderManagerFactory()
      guard let vpnManager = try await VPNConfigurationManager.load(using: factory),
        vpnManager.isEnabled
      else {
        throw CLIError("No enabled VPN configuration found. Open Firezone once to set it up.")
      }

      let signIn = try vpnManager.signInSettings()
      let session = try VPNProfile.session(for: vpnManager)
      guard session.status == .disconnected else {
        throw CLIError("Firezone is already connected. Run `firezone disconnect` first.")
      }

      var token = machineToken
      token.signInSettings = signIn
      if try await MachineToken.save(token) {
        Log.warning(
          """
          The user logged in to this Mac has a token of their own, which is used first. That \
          tunnel stops when they log out. Sign them out of Firezone to use the machine's token.
          """)
      }
      try IPCClient.start(session: session)

      return (session, signIn)
    }

    @MainActor
    private func startTunnel(
      overrides: ProviderOverrides
    ) async throws -> (session: any TunnelSessionProtocol, signIn: SignInSettings) {
      // The app registers this agent too, but the CLI can be used without ever opening the app.
      do {
        try await LaunchAgentManager.syncKeychainAgent()
      } catch {
        Log.warning("Could not register the keychain agent: \(error)")
      }

      let factory = NETunnelProviderManagerFactory()
      let vpnManager: VPNConfigurationManager
      if let existing = try await VPNConfigurationManager.load(using: factory) {
        vpnManager = existing
      } else {
        Log.info("Creating VPN configuration")
        vpnManager = try await VPNConfigurationManager.create(using: factory)
      }

      // The extension reads providerConfiguration at start, so save before starting.
      try await vpnManager.save(overrides: overrides)
      try await vpnManager.enable()

      let signIn = try vpnManager.signInSettings()
      let session = try VPNProfile.session(for: vpnManager)

      // A supplied token beats whatever the Keychain has, which is what the extension falls
      // back to when handed nothing.
      if var supplied = Self.suppliedToken() {
        supplied.signInSettings = signIn
        try supplied.save(to: .user)
        try IPCClient.start(session: session, identityReference: nil)
      } else {
        try IPCClient.start(session: session)
      }

      return (session, signIn)
    }
  }
}
