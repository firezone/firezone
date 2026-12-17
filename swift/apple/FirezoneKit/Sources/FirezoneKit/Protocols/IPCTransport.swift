//
//  IPCTransport.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation

/// Carries requests to the extension and returns a stream of tunnel updates.
/// The session selects XPC on macOS and NetworkExtension provider messages on iOS.
@MainActor
public protocol IPCTransport {
  func send(_ message: ProviderMessage) async throws -> Data?

  /// Delivers current values on subscription, then individual changes.
  func tunnelUpdates() -> AsyncStream<TunnelUpdate>

  #if os(macOS)
    /// The sandboxed app cannot read the system extension's log directory.
    /// The extension writes an archive of its logs into `file`.
    func exportLogs(to file: FileHandle) async throws
  #endif
}

#if os(iOS)
  import UIKit
  import notify

  /// The iOS extension can only answer the app, so it posts a Darwin notification
  /// when something changed. The notification carries no data and has no
  /// authenticated sender. The app reads the values from the provider.
  public enum TunnelChangeSignal {
    private static var name: String { BundleHelper.appGroupId + ".tunnel-changed" }

    public static func post() {
      notify_post(name)
    }

    /// Yields when the app should read: at once, on every signal and whenever the
    /// app becomes active, because iOS can drop signals while the app is suspended.
    @MainActor
    static func observe() -> AsyncStream<Void> {
      AsyncStream(bufferingPolicy: .bufferingNewest(1)) { stream in
        var token: Int32 = 0
        let result = notify_register_dispatch(name, &token, .main) { _ in stream.yield() }
        if result != NOTIFY_STATUS_OK { Log.warning("Failed to observe tunnel changes: \(result)") }

        let foreground = Task {
          for await _ in NotificationCenter.default.notifications(
            named: UIApplication.didBecomeActiveNotification)
          {
            stream.yield()
          }
        }
        stream.onTermination = { [token] _ in
          foreground.cancel()
          if result == NOTIFY_STATUS_OK { notify_cancel(token) }
        }
        stream.yield()
      }
    }
  }

  /// The iOS app extension can only reply to a message from the app.
  struct ProviderMessageTransport: IPCTransport {
    let sendMessage: (Data, @escaping @Sendable (Data?) -> Void) throws -> Void

    func send(_ message: ProviderMessage) async throws -> Data? {
      let data = try PropertyListEncoder().encode(message)
      return try await withCheckedThrowingContinuation { continuation in
        do {
          try sendMessage(data) { continuation.resume(returning: $0) }
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }

    func tunnelUpdates() -> AsyncStream<TunnelUpdate> {
      updates(on: TunnelChangeSignal.observe())
    }

    func updates(on signals: AsyncStream<Void>) -> AsyncStream<TunnelUpdate> {
      AsyncStream { stream in
        let task = Task {
          for await _ in signals {
            do {
              guard let data = try await send(.getUpdates) else { throw IPCClient.Error.noIPCData }
              let updates = try PropertyListDecoder().decode([TunnelUpdate].self, from: data)
              for update in updates { stream.yield(update) }
            } catch {
              Log.error(error)
            }
          }
          stream.finish()
        }
        stream.onTermination = { _ in task.cancel() }
      }
    }
  }
#endif
