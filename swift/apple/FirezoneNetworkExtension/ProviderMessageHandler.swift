//
//  ProviderMessageHandler.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import FirezoneKit
import Foundation
import os

#if os(macOS)
  /// Connects the process-wide XPC server to the adapter of the current VPN session.
  /// The server outlives individual sessions. Only the attached adapter can publish
  /// or answer requests, even if an earlier session finishes stopping late.
  enum TunnelXPCSession {
    private struct Session: Sendable {
      weak var adapter: Adapter?
    }
    private static let session = OSAllocatedUnfairLock(initialState: Session())

    private static let handler = ProviderMessageHandler()

    static let server = TunnelXPCServer(
      handle: { message, reply in
        let adapter = session.withLock { $0.adapter }
        handler.handle(message, adapter: adapter, completionHandler: reply)
      },
      writeLogs: { try TunnelLogArchive.write(to: $0) })

    static func attach(_ adapter: Adapter) {
      session.withLock {
        server.clearCurrentValues()
        $0.adapter = adapter
      }
    }

    static func detach(_ adapter: Adapter) {
      session.withLock {
        guard $0.adapter === adapter else { return }
        $0.adapter = nil
        server.clearCurrentValues()
      }
    }

    static func publish(
      _ update: TunnelUpdate, currentValues: [TunnelUpdate], from adapter: Adapter
    ) {
      session.withLock {
        guard $0.adapter === adapter else { return }
        do { try server.publish(update, currentValues: currentValues) } catch { Log.error(error) }
      }
    }
  }
#endif

/// Answers app and CLI requests on both platforms.
final class ProviderMessageHandler: Sendable {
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
    case .getUpdates:
      guard let adapter else { return nil }
      return try PropertyListEncoder().encode(await adapter.readUpdates())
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
    case .drainFlowLogs:
      if let folder = SharedAccess.flowLogsFolderURL?.path {
        await Task.detached(priority: .utility) { drainFlowLogs(spoolDir: folder) }.value
      }
    }
    return nil
  }
}
