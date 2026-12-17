//
//  PendingTunnelUpdates.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation

#if os(iOS)
  /// The iOS extension keeps the latest value of each field between provider reads.
  /// Duplicate failures for the same resource and reason collapse into one notification.
  /// Unread failures expire after 15 seconds.
  public struct PendingTunnelUpdates: Sendable {
    private var latestValues: [TunnelUpdate.ReplayableField: TunnelUpdate] = [:]
    private var changedFields: Set<TunnelUpdate.ReplayableField> = []
    private var resourceFailures: [UnreachableResource: ContinuousClock.Instant] = [:]

    public init() {}

    public mutating func record(_ update: TunnelUpdate, now: ContinuousClock.Instant = .now) {
      if let field = update.replayableField {
        latestValues[field] = update
        changedFields.insert(field)
      } else if case .unreachable(let resource) = update {
        resourceFailures = resourceFailures.filter { $0.value > now }
        resourceFailures[resource] = now + .seconds(15)
      }
    }

    public mutating func discardResourceFailures(for resourceId: String) {
      resourceFailures = resourceFailures.filter { $0.key.resourceId != resourceId }
    }

    /// A successful read consumes changes and resource failures. A foreground refresh
    /// also includes unchanged values so the app can recover after suspension.
    public mutating func drain(includeCurrent: Bool, now: ContinuousClock.Instant = .now) throws
      -> Data
    {
      var updates = TunnelUpdate.ReplayableField.allCases.compactMap { field in
        includeCurrent || changedFields.contains(field) ? latestValues[field] : nil
      }
      for (resource, expiry) in resourceFailures where expiry > now {
        updates.append(.unreachable(resource))
      }
      let data = try PropertyListEncoder().encode(updates)
      changedFields.removeAll()
      resourceFailures.removeAll()
      return data
    }
  }
#endif
