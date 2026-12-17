//
//  TunnelStatePublisher.swift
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
      var latest: [TunnelUpdate.Field: Data] = [:]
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
        for field in TunnelUpdate.Field.allCases {
          if let data = state.latest[field] { client.send(data) }
        }
      }
    }

    public func reset() {
      state.withLockUnchecked { $0.latest.removeAll() }
    }

    public func publish(_ update: TunnelUpdate) throws {
      let data = try PropertyListEncoder().encode(update)
      state.withLockUnchecked { state in
        if let field = update.field { state.latest[field] = data }
        for client in state.clients.values { client.send(data) }
      }
    }
  }
#else
  /// Darwin notifications can coalesce. Keep the newest value per field and
  /// deduplicate short-lived alerts until the app reads them.
  public struct PendingTunnelUpdates: Sendable {
    private var latest: [TunnelUpdate.Field: TunnelUpdate] = [:]
    private var changed: Set<TunnelUpdate.Field> = []
    private var alerts: [UnreachableResource: ContinuousClock.Instant] = [:]

    public init() {}

    public mutating func record(_ update: TunnelUpdate, now: ContinuousClock.Instant = .now) {
      if let field = update.field {
        latest[field] = update
        changed.insert(field)
      } else if case .unreachable(let resource) = update {
        alerts = alerts.filter { $0.value > now }
        alerts[resource] = now + .seconds(15)
      }
    }

    public mutating func discardAlerts(for resourceId: String) {
      alerts = alerts.filter { $0.key.resourceId != resourceId }
    }

    public mutating func take(includeCurrent: Bool, now: ContinuousClock.Instant = .now) throws
      -> Data
    {
      var updates = TunnelUpdate.Field.allCases.compactMap { field in
        includeCurrent || changed.contains(field) ? latest[field] : nil
      }
      for (resource, expiry) in alerts where expiry > now {
        updates.append(.unreachable(resource))
      }
      let data = try PropertyListEncoder().encode(updates)
      changed.removeAll()
      alerts.removeAll()
      return data
    }
  }
#endif
