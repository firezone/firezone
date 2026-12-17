//
//  ProviderMessageHandler.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import FirezoneKit
import Foundation
import os

#if os(macOS)
  /// Routes updates from the active VPN adapter to the process-wide XPC broadcaster.
  /// The listener outlives individual VPN sessions. Only the attached adapter can
  /// publish or clear values, even if an earlier session finishes stopping late.
  struct TunnelUpdateDelivery {
    private struct Session: Sendable {
      weak var adapter: Adapter?
    }
    private static let session = OSAllocatedUnfairLock(initialState: Session())

    static let broadcaster = XPCUpdateBroadcaster()

    static var adapter: Adapter? { session.withLock { $0.adapter } }

    static func attach(_ adapter: Adapter) {
      session.withLock {
        broadcaster.clearCurrentValues()
        $0.adapter = adapter
      }
    }

    static func detach(_ adapter: Adapter) {
      session.withLock {
        guard $0.adapter === adapter else { return }
        $0.adapter = nil
        broadcaster.clearCurrentValues()
      }
    }

    func publish(_ update: TunnelUpdate, from adapter: Adapter) {
      Self.session.withLock {
        guard $0.adapter === adapter else { return }
        do { try Self.broadcaster.publish(update) } catch { Log.error(error) }
      }
    }

    // XPC delivers updates immediately and has no pending notifications.
    func drainPendingUpdates(includeCurrent: Bool) throws -> Data? { nil }
    func discardResourceFailures(for resourceId: String) {}
  }

  extension ProviderMessageHandler: XPCRequestHandler {
    func handle(_ message: Data, reply: @escaping @Sendable (Data?) -> Void) {
      handle(message, adapter: TunnelUpdateDelivery.adapter, completionHandler: reply)
    }
  }
#else
  /// Each iOS adapter buffers its own updates and signals the app to read them.
  struct TunnelUpdateDelivery {
    private var pending = PendingTunnelUpdates()

    // NetworkExtension routes requests directly to the owning provider.
    static func attach(_ adapter: Adapter) {}
    static func detach(_ adapter: Adapter) {}

    mutating func publish(_ update: TunnelUpdate, from adapter: Adapter) {
      pending.record(update)
      ProviderReadTrigger.signalChangesAvailable()
    }

    mutating func drainPendingUpdates(includeCurrent: Bool) throws -> Data? {
      try pending.drain(includeCurrent: includeCurrent)
    }

    mutating func discardResourceFailures(for resourceId: String) {
      pending.discardResourceFailures(for: resourceId)
    }
  }
#endif

/// Answers app and CLI requests on both platforms. Each XPC connection or iOS
/// provider gets its own handler so concurrent log exports have separate cursors.
final class ProviderMessageHandler: Sendable {
  private let archive = OSAllocatedUnfairLock<TunnelLogArchive?>(uncheckedState: nil)

  func handle(
    _ message: Data, adapter: Adapter?, completionHandler: @escaping @Sendable (Data?) -> Void
  ) {
    guard let request = try? PropertyListDecoder().decode(ProviderMessage.self, from: message)
    else {
      Log.debug("Ignoring an unknown app message")
      return completionHandler(nil)
    }

    Task {
      do {
        completionHandler(try await reply(to: request, adapter: adapter))
      } catch {
        Log.error(error)
        completionHandler(nil)
      }
    }
  }

  private func reply(to request: ProviderMessage, adapter: Adapter?) async throws -> Data? {
    switch request {
    case .setInternetResourceEnabled(let enabled):
      await adapter?.setInternetResourceEnabled(enabled)
    case .setLogFilter(let filter):
      guard let logDir = SharedAccess.connlibLogFolderURL?.path else {
        Log.error("Cannot update log filter: log directory unavailable")
        return nil
      }
      try configureLogger(
        logDir: logDir, logFilter: filter, flowLogsDir: SharedAccess.flowLogsFolderURL?.path)
    case .setAdditionalHostCandidates(let ips):
      await adapter?.setAdditionalHostCandidates(ips)
    case .manualReset:
      await adapter?.reset(reason: .requestedByUser)
    case .setForceRelayedConnections(let enabled):
      await adapter?.setForceRelayedConnections(enabled)
    case .signOut:
      try Token.delete()
    case .getUpdates(let includeCurrent):
      return try await adapter?.drainPendingUpdates(includeCurrent: includeCurrent)
    case .getResources:
      guard let adapter else { return nil }
      return try PropertyListEncoder().encode(await adapter.resources)
    case .getStatus:
      return try PropertyListEncoder().encode(await adapter?.tunnelStatus ?? .disconnected)
    case .getEncodedFirezoneId:
      guard let rawId = PacketTunnelProvider.firezoneId else {
        Log.error(PacketTunnelProviderError.firezoneIdIsInvalid)
        return nil
      }
      return FirezoneId(uuid: rawId).encoded.data(using: .utf8)
    case .clearLogs:
      try Log.clear(in: SharedAccess.logFolderURL)
    case .getLogFolderSize:
      guard let folder = SharedAccess.logFolderURL else { return nil }
      let size = await Log.size(of: folder)
      return withUnsafeBytes(of: size) { Data($0) }
    case .exportLogs:
      return try nextLogChunk()
    case .drainFlowLogs:
      if let folder = SharedAccess.flowLogsFolderURL?.path {
        await Task.detached(priority: .utility) { drainFlowLogs(spoolDir: folder) }.value
      }
    }
    return nil
  }

  private func nextLogChunk() throws -> Data? {
    try archive.withLockUnchecked { current in
      guard let folder = SharedAccess.logFolderURL else { return nil }
      let archive = try current ?? TunnelLogArchive(source: folder)
      current = nil
      let chunk = try archive.readChunk()
      let data = try PropertyListEncoder().encode(chunk)
      if !chunk.done { current = archive }
      return data
    }
  }
}
