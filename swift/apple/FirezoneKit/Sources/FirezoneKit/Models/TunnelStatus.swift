//
//  TunnelStatus.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

/// What the extension knows about the session.
public enum TunnelStatus: Codable, Equatable, Sendable {
  /// No tunnel is running. Whether a stored token would still work is not knowable
  /// until it is tried, so nothing is said about it.
  case disconnected
  /// The tunnel is up and the portal has not yet said who this is.
  case connecting
  /// The portal has named the session. Either can be empty when it did not.
  case connected(accountSlug: String?, actorName: String?)
}
