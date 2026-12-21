//
//  KeychainAgentConnection.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation

  @testable import FirezoneKit

  /// Connects a keychain agent serving the token in `location` to `listener`.
  func connect(
    to listener: NSXPCListener,
    location: Token.Location = Token.Location(service: "test", keychain: FakeKeychain())
  ) -> NSXPCConnection {
    let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
    connection.remoteObjectInterface = NSXPCInterface(with: KeychainAgentXPC.self)
    connection.exportedInterface = NSXPCInterface(with: KeychainAgentTokenXPC.self)
    connection.exportedObject = UserKeychainService(location: location)
    connection.resume()
    return connection
  }

  func setActive(_ active: Bool, on connection: NSXPCConnection) async throws {
    let _: Void = try await withCheckedThrowingContinuation { continuation in
      let proxy = connection.remoteObjectProxyWithErrorHandler {
        continuation.resume(throwing: $0)
      }
      (proxy as? any KeychainAgentXPC)?.setActive(active) { continuation.resume() }
    }
  }
#endif
