//
//  KeychainAgents.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation

  @testable import FirezoneKit

  /// A keychain agent server and the agents connected to it, all in the test's process.
  ///
  /// macOS behaviour that no test checks against the real thing:
  /// - launchd starts one agent per login session and restarts it when it exits.
  /// - The extension's Mach service can be reached from every login session.
  /// - Both sides refuse a peer without the right code signature. The anonymous listener
  ///   has no such requirement.
  /// - Every connection here has the user ID of the test, so agents of different users
  ///   look the same to the server.
  @MainActor
  final class KeychainAgents {
    let server: KeychainAgentServer
    private let listener = NSXPCListener.anonymous()
    private var started: [KeychainAgentClient] = []

    init(
      someoneIsOnConsole: @escaping @Sendable () -> Bool = {
        KeychainAgentServer.someoneIsOnConsole()
      }
    ) {
      server = KeychainAgentServer(listener: listener, someoneIsOnConsole: someoneIsOnConsole)
    }

    /// Starts a client serving the token in `location`.
    func newClient(
      location: Token.Location = Token.Location(service: "test", keychain: FakeKeychain())
    ) -> KeychainAgentClient {
      let listener = self.listener
      let agent = KeychainAgentClient(
        tokens: UserKeychainService(location: location), isActive: false
      ) { NSXPCConnection(listenerEndpoint: listener.endpoint) }
      agent.start()
      started.append(agent)
      return agent
    }

    func stop() {
      for agent in started { agent.stop() }
      listener.invalidate()
    }
  }
#endif
