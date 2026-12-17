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

/// The iOS app extension can only reply to a message from the app.
struct ProviderMessageTransport: IPCTransport {
  let sendMessage: (Data, @escaping @Sendable (Data?) -> Void) throws -> Void

  func send(_ message: ProviderMessage) async throws -> Data? {
    let data = try PropertyListEncoder().encode(message)
    var response = try await request(data)
    if case .getStatus = message {
      // A newly started provider can briefly return empty replies.
      for _ in 1..<5 where response == nil {
        try await Task.sleep(for: .milliseconds(200))
        response = try await request(data)
      }
    }
    return response
  }

  private func request(_ data: Data) async throws -> Data? {
    try await withCheckedThrowingContinuation { continuation in
      do {
        try sendMessage(data) { continuation.resume(returning: $0) }
      } catch {
        continuation.resume(throwing: error)
      }
    }
  }

  func snapshot(since hash: Data) async throws -> StatePollResponse {
    guard let data = try await send(.pollUpdates(StatePollRequest(stateHash: hash))) else {
      throw IPCClient.Error.noIPCData
    }
    guard let response = try? PropertyListDecoder().decode(StatePollResponse.self, from: data),
      response.state == nil || response.stateHash != nil
    else { throw IPCClient.Error.decodeIPCDataFailed }
    return response
  }

  func stateUpdates() -> AsyncStream<TunnelUpdate> {
    AsyncStream { stream in
      let task = Task {
        var hash = Data()
        while !Task.isCancelled {
          do {
            let update = try await snapshot(since: hash)
            if let next = update.stateHash { hash = next }
            if let state = update.state {
              stream.yield(.session(state.session))
              stream.yield(.resources(state.resources.map(ResourceList.loaded) ?? .loading))
              stream.yield(.logStreaming(state.isLogStreamingActive))
            }
            for resource in Set(update.notifications) {
              stream.yield(.unreachable(resource))
            }
          } catch is CancellationError {
            break
          } catch IPCClient.Error.noIPCData {
            Log.debug("Tunnel did not answer the state poll")
          } catch {
            Log.error(error)
          }
          do { try await Task.sleep(for: .seconds(1)) } catch { break }
        }
        stream.finish()
      }
      stream.onTermination = { _ in task.cancel() }
    }
  }
}
