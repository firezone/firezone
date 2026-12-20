//
//  FakeKeychainAgent.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import Security
  import os

  @testable import FirezoneKit

  /// Connects a keychain agent holding `token` to `listener`. A `failing` agent replies to
  /// loads with a keychain error.
  func connect(to listener: NSXPCListener, token: Token? = nil, failing: Bool = false)
    -> NSXPCConnection
  {
    let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
    connection.remoteObjectInterface = NSXPCInterface(with: KeychainAgentXPC.self)
    connection.exportedInterface = NSXPCInterface(with: KeychainAgentTokenXPC.self)
    connection.exportedObject = FakeKeychainAgent(token: token, failing: failing)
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
    private let failing: Bool

    init(token: Token?, failing: Bool) {
      stored = OSAllocatedUnfairLock(initialState: token)
      self.failing = failing
    }

    func loadToken(reply: @escaping @Sendable (Data?, NSError?) -> Void) {
      if failing {
        reply(nil, NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed)))
        return
      }
      reply(stored.withLock { $0 }.flatMap { try? PropertyListEncoder().encode($0) }, nil)
    }

    func deleteToken(reply: @escaping @Sendable (NSError?) -> Void) {
      stored.withLock { $0 = nil }
      reply(nil)
    }
  }
#endif
