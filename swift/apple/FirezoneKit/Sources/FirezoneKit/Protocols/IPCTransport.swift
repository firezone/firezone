//
//  IPCTransport.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation

@MainActor
public protocol IPCTransport {
  func send(_ message: ProviderMessage) async throws -> Data?

  /// Delivers current values on subscription, then individual changes.
  func stateUpdates() -> AsyncStream<TunnelUpdate>
}

#if os(iOS)
  import Darwin
  import UIKit

  /// A Darwin notification is an unauthenticated hint. Only the provider can supply data.
  public enum TunnelChange: Sendable {
    case refresh, changed

    private static var name: String { BundleHelper.appGroupId + ".tunnel-changed" }

    public static func post() {
      notify_post(name)
    }

    @MainActor
    static func notifications() -> AsyncStream<TunnelChange> {
      AsyncStream(bufferingPolicy: .bufferingNewest(1)) { stream in
        var token: Int32 = 0
        let result = notify_register_dispatch(name, &token, .main) { _ in
          // A burst only needs one read. Never downgrade a pending foreground refresh.
          if case .dropped(.refresh) = stream.yield(.changed) { stream.yield(.refresh) }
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

    func stateUpdates() -> AsyncStream<TunnelUpdate> {
      updates(on: TunnelChange.notifications())
    }

    func updates(on changes: AsyncStream<TunnelChange>) -> AsyncStream<TunnelUpdate> {
      AsyncStream { stream in
        let task = Task {
          var needsRefresh = true
          for await change in changes {
            do {
              let request = ProviderMessage.getUpdates(
                includeCurrent: needsRefresh || change == .refresh)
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
