//
//  KeychainAgentClient+Testing.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation

  @testable import FirezoneKit

  extension KeychainAgentClient {
    /// A started agent connected to `listener`, serving the token in `location`.
    static func started(
      on listener: NSXPCListener,
      location: Token.Location = Token.Location(service: "test", keychain: FakeKeychain())
    ) -> KeychainAgentClient {
      let agent = KeychainAgentClient(
        tokens: UserKeychainService(location: location), isActive: false
      ) { NSXPCConnection(listenerEndpoint: listener.endpoint) }
      agent.start()
      return agent
    }
  }
#endif
