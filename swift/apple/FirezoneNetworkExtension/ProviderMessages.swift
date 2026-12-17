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
  enum ActiveTunnel {
    private struct Session: Sendable {
      weak var adapter: Adapter?
    }
    private static let session = OSAllocatedUnfairLock(initialState: Session())

    static let updates = TunnelStatePublisher()

    static var adapter: Adapter? { session.withLock { $0.adapter } }

    static func attach(_ adapter: Adapter) {
      session.withLock {
        updates.reset()
        $0.adapter = adapter
      }
    }

    static func detach(_ adapter: Adapter) {
      session.withLock {
        guard $0.adapter === adapter else { return }
        $0.adapter = nil
        updates.reset()
      }
    }

    static func publish(_ data: Data, from adapter: Adapter, snapshot: Bool) {
      session.withLock {
        guard $0.adapter === adapter else { return }
        updates.publish(data, snapshot: snapshot)
      }
    }
  }

  extension ProviderMessages: TunnelMessageHandler {
    func handle(_ message: Data, reply: @escaping @Sendable (Data?) -> Void) {
      handle(message, adapter: ActiveTunnel.adapter, completionHandler: reply)
    }
  }
#endif

/// Each XPC connection or VPN provider owns its own archive cursor.
final class ProviderMessages: Sendable {
  private let archive = OSAllocatedUnfairLock<TunnelLogArchive?>(uncheckedState: nil)

  func handle(
    _ message: Data, adapter: Adapter?, completionHandler: @escaping @Sendable (Data?) -> Void
  ) {
    let providerMessage: ProviderMessage
    do {
      providerMessage = try PropertyListDecoder().decode(ProviderMessage.self, from: message)
    } catch {
      // An app from another version can send messages this build does not know.
      Log.debug("Ignoring app message we cannot decode: \(error)")
      completionHandler(nil)
      return
    }

    do {
      switch providerMessage {

      case .setInternetResourceEnabled(let enabled):
        Task { @Sendable in
          await adapter?.setInternetResourceEnabled(enabled)
        }
        completionHandler(nil)

      case .setLogFilter(let logFilter):
        guard let logDir = SharedAccess.connlibLogFolderURL?.path else {
          Log.error("Cannot update log filter: log directory unavailable")
          completionHandler(nil)
          return
        }

        do {
          try configureLogger(
            logDir: logDir,
            logFilter: logFilter,
            flowLogsDir: SharedAccess.flowLogsFolderURL?.path
          )
        } catch {
          Log.error(error)
        }
        completionHandler(nil)

      case .setAdditionalHostCandidates(let ips):
        Task { @Sendable in
          await adapter?.setAdditionalHostCandidates(ips)
        }
        completionHandler(nil)

      case .manualReset:
        Task { @Sendable in
          await adapter?.reset(reason: .requestedByUser)
        }
        completionHandler(nil)

      case .setForceRelayedConnections(let enabled):
        Task { @Sendable in
          await adapter?.setForceRelayedConnections(enabled)
        }
        completionHandler(nil)

      case .signOut:
        do { try Token.delete() } catch { Log.error(error) }
        completionHandler(nil)
      case .pollUpdates(let request):
        guard let adapter else {
          // The system reports us as connected from the moment `startTunnel` returns, so
          // the app can poll before there is anything to poll. Answer "nothing changed"
          // rather than nothing at all, which the app can only read as a broken tunnel.
          Log.warning("Adapter is nil")
          let empty = StatePollResponse(stateChange: nil, notifications: [])
          completionHandler(try PropertyListEncoder().encode(empty))
          return
        }

        Task { @Sendable in
          let updates = await adapter.pollUpdates(request)
          completionHandler(updates)
        }
      case .getStatus:
        Task { @Sendable in
          // A cycle start never sets `adapter`, and a real start sets it before it
          // reports anything, so its absence means no tunnel rather than a young one.
          let status = await adapter?.tunnelStatus() ?? .disconnected
          do {
            completionHandler(try PropertyListEncoder().encode(status))
          } catch {
            // No answer beats a guessed one: the client reports the failure as such.
            Log.error(error)
            completionHandler(nil)
          }
        }
      case .getEncodedFirezoneId:
        // swiftlint:disable:next no_userdefaults_standard - Extension process defaults
        guard let rawId = UserDefaults.standard.string(forKey: "firezoneId") else {
          Log.error(PacketTunnelProviderError.firezoneIdIsInvalid)
          completionHandler(nil)
          return
        }
        let encodedId = FirezoneId(uuid: rawId).encoded
        completionHandler(encodedId.data(using: .utf8))
      case .clearLogs:
        clearLogs(completionHandler)
      case .getLogFolderSize:
        getLogFolderSize(completionHandler)
      case .exportLogs:
        completionHandler(try nextLogChunk())
      case .drainFlowLogs:
        // Ack after the drain: the app stops the tunnel on the response, reaping us.
        Task.detached(priority: .utility) { @Sendable in
          if let spoolDir = SharedAccess.flowLogsFolderURL?.path {
            drainFlowLogs(spoolDir: spoolDir)
          }

          completionHandler(nil)
        }
      }
    } catch {
      Log.error(error)
      completionHandler(nil)
    }
  }

  private func clearLogs(_ completionHandler: @escaping @Sendable (Data?) -> Void) {
    do {
      try Log.clear(in: SharedAccess.logFolderURL)
    } catch {
      Log.error(error)
    }

    completionHandler(nil)
  }

  private func getLogFolderSize(_ completionHandler: @escaping @Sendable (Data?) -> Void) {
    guard let logFolderURL = SharedAccess.logFolderURL
    else {
      completionHandler(nil)

      return
    }

    Task {
      let size = await Log.size(of: logFolderURL)
      let data = withUnsafeBytes(of: size) { Data($0) }

      completionHandler(data)
    }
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
