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
}
