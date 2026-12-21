//
//  FakeKeychainAgent.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import os

  @testable import FirezoneKit

  /// Connects a keychain agent holding `token` to `listener`.
  func connect(to listener: NSXPCListener, token: Token? = nil) -> NSXPCConnection {
    let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
    connection.remoteObjectInterface = NSXPCInterface(with: KeychainAgentXPC.self)
    connection.exportedInterface = NSXPCInterface(with: KeychainAgentTokenXPC.self)
    connection.exportedObject = FakeKeychainAgent(token: token)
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

  private final class FakeKeychainAgent: NSObject, KeychainAgentTokenXPC, Sendable {
    private let stored: OSAllocatedUnfairLock<Token?>

    init(token: Token?) {
      stored = OSAllocatedUnfairLock(initialState: token)
    }

    func loadToken(reply: @escaping @Sendable (Data?, NSError?) -> Void) {
      reply(stored.withLock { $0 }.flatMap { try? PropertyListEncoder().encode($0) }, nil)
    }

    func deleteToken(reply: @escaping @Sendable (NSError?) -> Void) {
      stored.withLock { $0 = nil }
      reply(nil)
    }
  }
#endif
