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
      var session: Data?
      var resources: Data?
      var logStreaming: Data?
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
        if let session = state.session { client.send(session) }
        if let resources = state.resources { client.send(resources) }
        if let logStreaming = state.logStreaming { client.send(logStreaming) }
      }
    }

    public func reset() {
      state.withLockUnchecked { state in
        state.session = nil
        state.resources = nil
        state.logStreaming = nil
      }
    }

    public func publish(_ update: TunnelUpdate) throws {
      let data = try PropertyListEncoder().encode(update)
      state.withLockUnchecked { state in
        switch update {
        case .session: state.session = data
        case .resources: state.resources = data
        case .logStreaming: state.logStreaming = data
        case .unreachable: break
        }
        for client in state.clients.values { client.send(data) }
      }
    }
  }
#endif
