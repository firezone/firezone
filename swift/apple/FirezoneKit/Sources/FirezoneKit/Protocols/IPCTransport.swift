//
//  IPCTransport.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation

@MainActor
public protocol IPCTransport {
  func send(_ message: ProviderMessage) async throws -> Data?
  #if os(macOS)
    /// One active subscription per app or CLI process, beginning with a full snapshot.
    func stateUpdates() -> AsyncStream<StatePollResponse>
  #endif
}

#if os(iOS)
  struct ProviderMessageTransport: IPCTransport {
    let session: any TunnelSessionProtocol

    func send(_ message: ProviderMessage) async throws -> Data? {
      let data = try PropertyListEncoder().encode(message)
      return try await withCheckedThrowingContinuation { continuation in
        do {
          try session.sendProviderMessage(data) { reply in
            continuation.resume(returning: reply)
          }
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }
#endif
