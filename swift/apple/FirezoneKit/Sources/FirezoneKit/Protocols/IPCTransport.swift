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
}

#if os(iOS)
  import Darwin
  import UIKit

  /// Tells the iOS app when to request updates. A Darwin notification carries no
  /// tunnel data and has no authenticated sender. Only the provider supplies values.
  public enum ProviderReadTrigger: Sendable {
    case refresh, changesAvailable

    private static var name: String { BundleHelper.appGroupId + ".tunnel-changed" }

    public static func signalChangesAvailable() {
      notify_post(name)
    }

    @MainActor
    static func observe() -> AsyncStream<ProviderReadTrigger> {
      AsyncStream(bufferingPolicy: .bufferingNewest(1)) { stream in
        var token: Int32 = 0
        let result = notify_register_dispatch(name, &token, .main) { _ in
          // A burst only needs one read. Never downgrade a pending foreground refresh.
          if case .dropped(.refresh) = stream.yield(.changesAvailable) { stream.yield(.refresh) }
        }
        if result != NOTIFY_STATUS_OK { Log.warning("Failed to observe tunnel changes: \(result)") }

        // iOS can coalesce notifications or suspend the app. Read current values
        // after registering and whenever the app returns to the foreground.
        let foreground = Task {
          for await _ in NotificationCenter.default.notifications(
            named: UIApplication.didBecomeActiveNotification)
          {
            stream.yield(.refresh)
          }
        }
        stream.onTermination = { [token] _ in
          foreground.cancel()
          if result == NOTIFY_STATUS_OK { notify_cancel(token) }
        }
        stream.yield(.refresh)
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
      updates(on: ProviderReadTrigger.observe())
    }

    func updates(on triggers: AsyncStream<ProviderReadTrigger>) -> AsyncStream<TunnelUpdate> {
      AsyncStream { stream in
        let task = Task {
          var needsRefresh = true
          for await trigger in triggers {
            do {
              let request = ProviderMessage.getUpdates(
                includeCurrent: needsRefresh || trigger == .refresh)
              guard let data = try await send(request) else { throw IPCClient.Error.noIPCData }
              let updates = try PropertyListDecoder().decode([TunnelUpdate].self, from: data)
              needsRefresh = false
              for update in updates { stream.yield(update) }
            } catch {
              needsRefresh = true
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
