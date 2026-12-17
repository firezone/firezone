//
//  XPCTransportTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import Testing

  @testable import FirezoneKit

  @MainActor
  @Suite("Tunnel XPC", .timeLimit(.minutes(1)))
  struct XPCTransportTests {
    private struct Echo: TunnelMessageHandler {
      func handle(_ message: Data, reply: @escaping @Sendable (Data?) -> Void) {
        guard let request = try? PropertyListDecoder().decode(ProviderMessage.self, from: message)
        else { return reply(nil) }
        if case .signOut = request { return reply(nil) }
        reply(message)
      }
    }

    @Test("Requests share a connection and preserve the provider payload and nil replies")
    func roundTrip() async throws {
      let listener = NSXPCListener.anonymous()
      let service = TunnelXPCListener(listener: listener) { Echo() }
      defer {
        withExtendedLifetime(service) { listener.invalidate() }
      }

      var opens = 0
      let transport = XPCTransport {
        opens += 1
        return NSXPCConnection(listenerEndpoint: listener.endpoint)
      }

      let data = try #require(try await transport.send(.setLogFilter("trace")))
      let request = try PropertyListDecoder().decode(ProviderMessage.self, from: data)
      guard case .setLogFilter("trace") = request else {
        Issue.record("Unexpected message")
        return
      }
      #expect(try await transport.send(.signOut) == nil)
      #expect(opens == 1)
    }

    @Test("An unavailable service throws instead of hanging or reporting an empty reply")
    func unavailable() async {
      let listener = NSXPCListener.anonymous()
      let endpoint = listener.endpoint
      listener.invalidate()
      let transport = XPCTransport { NSXPCConnection(listenerEndpoint: endpoint) }
      await #expect(throws: (any Error).self) {
        _ = try await transport.send(.getStatus)
      }
    }
  }
#endif
