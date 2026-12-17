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

    private func snapshot(_ name: String) throws -> Data {
      let change = try ConnlibState.makeIfChanged(
        resources: [], isLogStreamingActive: false, actorName: name, comparedTo: Data())
      return try PropertyListEncoder().encode(
        StatePollResponse(stateChange: change, notifications: []))
    }

    @Test("Each app receives the current snapshot, then live updates without replaying alerts")
    func multipleClients() async throws {
      let listener = NSXPCListener.anonymous()
      let updates = TunnelStatePublisher()
      let service = TunnelXPCListener(listener: listener, updates: updates) { Echo() }
      defer { withExtendedLifetime(service) { listener.invalidate() } }

      let first = XPCTransport { NSXPCConnection(listenerEndpoint: listener.endpoint) }
      let second = XPCTransport { NSXPCConnection(listenerEndpoint: listener.endpoint) }
      updates.publish(try snapshot("Jane"), snapshot: true)
      var app = first.stateUpdates().makeAsyncIterator()
      let initial = await app.next()
      #expect(initial?.state?.actorName == "Jane")

      let alert = UnreachableResource(resourceId: "resource", reason: .offline)
      let notification = StatePollResponse(stateChange: nil, notifications: [alert])
      updates.publish(try PropertyListEncoder().encode(notification), snapshot: false)
      let event = await app.next()
      #expect(event?.notifications == [alert])

      var cli = second.stateUpdates().makeAsyncIterator()
      let current = await cli.next()
      #expect(current?.state?.actorName == "Jane")
      #expect(current?.notifications.isEmpty == true)

      updates.publish(Data([0xFF]), snapshot: false)
      updates.publish(try snapshot("Alex"), snapshot: true)
      let appUpdate = await app.next()
      let cliUpdate = await cli.next()
      #expect(appUpdate?.state?.actorName == "Alex")
      #expect(cliUpdate?.stateHash == appUpdate?.stateHash)
    }

    @Test("An invalidated connection resubscribes and gets a fresh snapshot")
    func reconnect() async throws {
      let listener = NSXPCListener.anonymous()
      let updates = TunnelStatePublisher()
      let service = TunnelXPCListener(listener: listener, updates: updates) { Echo() }
      defer { withExtendedLifetime(service) { listener.invalidate() } }

      var connections: [NSXPCConnection] = []
      let transport = XPCTransport {
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connections.append(connection)
        return connection
      }
      updates.publish(try snapshot("Jane"), snapshot: true)
      var stream = transport.stateUpdates().makeAsyncIterator()
      let initial = await stream.next()
      #expect(initial?.state?.actorName == "Jane")

      let connection = try #require(connections.first)
      connection.invalidate()
      let restored = await stream.next()
      #expect(restored?.state?.actorName == "Jane")
      #expect(connections.count == 2)
    }

    @Test("An unavailable service throws instead of hanging or reporting an empty reply")
    func unavailable() async {
      let listener = NSXPCListener.anonymous()
      let endpoint = listener.endpoint
      listener.resume()
      listener.invalidate()
      let transport = XPCTransport { NSXPCConnection(listenerEndpoint: endpoint) }
      await #expect(throws: (any Error).self) {
        _ = try await transport.send(.getStatus)
      }
    }
  }
#endif
