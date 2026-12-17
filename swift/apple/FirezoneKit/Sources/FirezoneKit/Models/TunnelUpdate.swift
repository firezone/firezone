//
//  TunnelUpdate.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

/// One event from the tunnel extension to the app or CLI.
public enum TunnelUpdate: Codable, Equatable, Sendable {
  case session(TunnelStatus)
  case resources(ResourceList)
  case logStreaming(Bool)

  /// A one-time failure to reach a resource. All gateways are offline or the
  /// client and gateway versions are incompatible.
  case unreachable(UnreachableResource)

  /// A new subscriber receives the latest value of each field, in this order.
  enum ReplayableField: CaseIterable { case session, resources, logStreaming }

  var replayableField: ReplayableField? {
    switch self {
    case .session: .session
    case .resources: .resources
    case .logStreaming: .logStreaming
    case .unreachable: nil
    }
  }
}

public enum UnreachableReason: Hashable, Encodable, Decodable, Sendable {
  case offline
  case versionMismatch
}

public struct UnreachableResource: Hashable, Encodable, Decodable, Sendable {
  public let resourceId: String
  public let reason: UnreachableReason

  public init(resourceId: String, reason: UnreachableReason) {
    self.resourceId = resourceId
    self.reason = reason
  }
}
