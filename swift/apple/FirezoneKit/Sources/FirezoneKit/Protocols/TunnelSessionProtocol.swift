//
//  TunnelSessionProtocol.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
@preconcurrency import NetworkExtension

/// Abstracts the slice of `NETunnelProviderSession` that the GUI talks to, so a
/// mock session can drive `Store` without a real Network Extension.
public protocol TunnelSessionProtocol: AnyObject, Sendable {
  /// Requests travel over XPC on macOS and NetworkExtension provider messages on iOS.
  @MainActor func send(_ message: IPCMessage) async throws -> Data?
  /// Delivers current values on subscription, then individual changes.
  @MainActor func tunnelUpdates() -> AsyncStream<TunnelUpdate>
  #if os(macOS)
    /// The sandboxed app cannot read the system extension's log directory.
    /// The extension writes an archive of its logs into `file`.
    @MainActor func exportLogs(to file: FileHandle) async throws
  #endif
  var status: NEVPNStatus { get }
  /// Every status the session takes on from now, in order.
  func statusUpdates() -> AsyncStream<NEVPNStatus>
  // swiftlint:disable:next discouraged_optional_collection
  func startTunnel(options: [String: Any]?) throws
  func stopTunnel()
  func fetchLastDisconnectError(completionHandler: @escaping @Sendable (Error?) -> Void)
}

extension NETunnelProviderSession: TunnelSessionProtocol {
  #if os(macOS)
    @MainActor public func send(_ message: IPCMessage) async throws -> Data? {
      try await XPCTransport.shared.send(message)
    }

    @MainActor public func tunnelUpdates() -> AsyncStream<TunnelUpdate> {
      XPCTransport.shared.tunnelUpdates()
    }

    @MainActor public func exportLogs(to file: FileHandle) async throws {
      try await XPCTransport.shared.exportLogs(to: file)
    }
  #else
    @MainActor private var providerMessages: ProviderMessageTransport {
      ProviderMessageTransport { data, reply in
        try self.sendProviderMessage(data, responseHandler: reply)
      }
    }

    @MainActor public func send(_ message: IPCMessage) async throws -> Data? {
      try await providerMessages.send(message)
    }

    @MainActor public func tunnelUpdates() -> AsyncStream<TunnelUpdate> {
      providerMessages.tunnelUpdates()
    }
  #endif

  /// Every connection in the process posts `NEVPNStatusDidChange` with itself as the
  /// object; only this session's are passed on.
  public func statusUpdates() -> AsyncStream<NEVPNStatus> {
    AsyncStream { continuation in
      let task = Task {
        for await notification in NotificationCenter.default.notifications(
          named: .NEVPNStatusDidChange)
        {
          guard let sender = notification.object as? NETunnelProviderSession, sender === self
          else { continue }

          continuation.yield(self.status)
        }
        continuation.finish()
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }
}
