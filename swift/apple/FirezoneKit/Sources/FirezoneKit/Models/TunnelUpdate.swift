//
//  TunnelUpdate.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

/// Each update replaces one value or delivers a single notification.
public enum TunnelUpdate: Codable, Equatable, Sendable {
  case session(TunnelStatus)
  case resources(ResourceList)
  case logStreaming(Bool)
  case unreachable(UnreachableResource)

  /// Only durable values are replayed to a new subscriber.
  enum Field: CaseIterable { case session, resources, logStreaming }

  var field: Field? {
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
