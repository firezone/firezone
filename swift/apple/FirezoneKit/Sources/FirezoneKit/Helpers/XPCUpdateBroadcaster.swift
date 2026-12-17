//
//  XPCUpdateBroadcaster.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation

#if os(macOS)
  import os

  /// Sends each change to every subscribed XPC client. A new app or CLI gets
  /// current values first, without replaying previous resource failures.
  /// Registration, replay and subsequent sends are ordered together.
  /// Only one-way XPC sends run under the lock. No client reply is awaited.
  public final class XPCUpdateBroadcaster: Sendable {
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
      var latestValues: [TunnelUpdate.ReplayableField: Data] = [:]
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
        guard token != nil, let client = state.clients[id] else { return }
        for field in TunnelUpdate.ReplayableField.allCases {
          if let data = state.latestValues[field] { client.send(data) }
        }
      }
    }

    /// A VPN session can end while the app and CLI remain connected to the extension.
    public func clearCurrentValues() {
      state.withLockUnchecked { $0.latestValues.removeAll() }
    }

    public func publish(_ update: TunnelUpdate) throws {
      let data = try PropertyListEncoder().encode(update)
      state.withLockUnchecked { state in
        if let field = update.replayableField { state.latestValues[field] = data }
        for client in state.clients.values { client.send(data) }
      }
    }
  }
#endif
