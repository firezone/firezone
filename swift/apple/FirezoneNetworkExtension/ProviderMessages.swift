//
//  ProviderMessages.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import FirezoneKit
import Foundation
import os

#if os(macOS)
  // The listener lives across sessions. A late stop from a previous session
  // must not detach its replacement, or keep the old adapter alive.
  final class TunnelService: Sendable {
    static let shared = TunnelService()

    private struct Session: Sendable {
      weak var adapter: Adapter?
    }
    private let session = OSAllocatedUnfairLock(initialState: Session())

    let updates = TunnelStatePublisher()

    var adapter: Adapter? { session.withLock { $0.adapter } }

    static func attach(_ adapter: Adapter) {
      shared.session.withLock {
        shared.updates.reset()
        $0.adapter = adapter
      }
    }

    static func detach(_ adapter: Adapter) {
      shared.session.withLock {
        guard $0.adapter === adapter else { return }
        $0.adapter = nil
        shared.updates.reset()
      }
    }

    func publish(_ update: TunnelUpdate, from adapter: Adapter) throws {
      try session.withLock {
        guard $0.adapter === adapter else { return }
        try updates.publish(update)
      }
    }
  }

  extension ProviderMessages: TunnelMessageHandler {
    func handle(_ message: Data, reply: @escaping @Sendable (Data?) -> Void) {
      handle(message, adapter: TunnelService.shared.adapter, completionHandler: reply)
    }
  }
#else
  enum TunnelService {
    static func attach(_ adapter: Adapter) {}
    static func detach(_ adapter: Adapter) {}
  }
#endif

/// Each XPC connection or VPN provider owns its own archive cursor.
final class ProviderMessages: Sendable {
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
      #if os(iOS)
        return try await adapter?.takeUpdates(includeCurrent: includeCurrent)
      #else
        return nil
      #endif
    case .getResources:
      guard let adapter else { return nil }
      return try PropertyListEncoder().encode(await adapter.currentResources())
    case .getStatus:
      return try PropertyListEncoder().encode(await adapter?.tunnelStatus() ?? .disconnected)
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
      let archive = current ?? TunnelLogArchive(source: folder)
      if current == nil { try archive.archive() }
      current = nil
      let (chunk, done) = try archive.readChunk()
      if !done { current = archive }
      return chunk
    }
  }
}
