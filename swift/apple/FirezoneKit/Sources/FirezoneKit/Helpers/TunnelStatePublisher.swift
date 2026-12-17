//
//  TunnelStatePublisher.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import os

  /// Registration, initial snapshot and subsequent sends are ordered together.
  /// Only one-way XPC sends run under the lock. No client reply is awaited.
  public final class TunnelStatePublisher: Sendable {
    private struct Client {
      let connection: NSXPCConnection
      var subscription: String?

      func send(_ data: Data) {
        guard let subscription,
          let app = connection.remoteObjectProxy as? any AppXPC
        else { return }
        app.stateChanged(data, subscription: subscription)
      }
    }

    private struct State {
      var clients: [UUID: Client] = [:]
      var snapshot: Data?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    public init() {}

    func register(_ connection: NSXPCConnection, id: UUID) {
      state.withLockUnchecked { $0.clients[id] = Client(connection: connection) }
      connection.invalidationHandler = { [weak self] in
        self?.state.withLockUnchecked { $0.clients[id] = nil }
      }
    }

    func subscribe(_ id: UUID, token: String?) {
      state.withLockUnchecked { state in
        state.clients[id]?.subscription = token
        if let snapshot = state.snapshot { state.clients[id]?.send(snapshot) }
      }
    }

    public var snapshot: Data? {
      state.withLockUnchecked { $0.snapshot }
    }

    public func reset() {
      state.withLockUnchecked { $0.snapshot = nil }
    }

    public func publish(_ data: Data, snapshot: Bool) {
      state.withLockUnchecked { state in
        if snapshot { state.snapshot = data }
        for client in state.clients.values { client.send(data) }
      }
    }
  }
#endif
