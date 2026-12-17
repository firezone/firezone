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
    private func echoServer(_ listener: NSXPCListener) -> TunnelXPCServer {
      TunnelXPCServer(
        listener: listener,
        handle: { message, reply in
          guard
            let request = try? PropertyListDecoder().decode(ProviderMessage.self, from: message)
          else { return reply(nil) }
          if case .signOut = request { return reply(nil) }
          reply(message)
        },
        writeLogs: { try $0.write(contentsOf: Data("logs".utf8)) })
    }

    @Test("Requests share a connection and preserve the provider payload and nil replies")
    func roundTrip() async throws {
      let listener = NSXPCListener.anonymous()
      let service = echoServer(listener)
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

    @Test(
      "Clients get each current value and then only the changes, without replaying resource failures"
    )
    func multipleClients() async throws {
      let listener = NSXPCListener.anonymous()
      let service = echoServer(listener)
      defer { withExtendedLifetime(service) { listener.invalidate() } }

      let first = XPCTransport { NSXPCConnection(listenerEndpoint: listener.endpoint) }
      let second = XPCTransport { NSXPCConnection(listenerEndpoint: listener.endpoint) }
      let session = TunnelUpdate.session(.connected(accountSlug: "acme", actorName: "Jane"))
      try service.publish(
        .logStreaming(false), currentValues: [session, .resources(.loading), .logStreaming(false)])
      var app = first.tunnelUpdates().makeAsyncIterator()
      for expected in [session, .resources(.loading), .logStreaming(false)] {
        let event = await app.next()
        #expect(event == expected)
      }

      let failure = UnreachableResource(resourceId: "resource", reason: .offline)
      let loaded: [TunnelUpdate] = [session, .resources(.loaded([])), .logStreaming(false)]
      try service.publish(.resources(.loaded([])), currentValues: loaded)
      try service.publish(.unreachable(failure), currentValues: loaded)
      let resources = await app.next()
      let notification = await app.next()
      #expect(resources == .resources(.loaded([])))
      #expect(notification == .unreachable(failure))

      var cli = second.tunnelUpdates().makeAsyncIterator()
      for expected in loaded {
        let event = await cli.next()
        #expect(event == expected)
      }

      try service.publish(
        .logStreaming(true), currentValues: [session, .resources(.loaded([])), .logStreaming(true)])
      let appUpdate = await app.next()
      let cliUpdate = await cli.next()
      #expect(appUpdate == .logStreaming(true))
      #expect(cliUpdate == appUpdate)
    }

    @Test("An invalidated connection resubscribes and gets the current values")
    func reconnect() async throws {
      let listener = NSXPCListener.anonymous()
      let service = echoServer(listener)
      defer { withExtendedLifetime(service) { listener.invalidate() } }

      var connections: [NSXPCConnection] = []
      let transport = XPCTransport {
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connections.append(connection)
        return connection
      }
      try service.publish(.resources(.loaded([])), currentValues: [.resources(.loaded([]))])
      var stream = transport.tunnelUpdates().makeAsyncIterator()
      let initial = await stream.next()
      #expect(initial == .resources(.loaded([])))

      let connection = try #require(connections.first)
      connection.invalidate()
      let restored = await stream.next()
      #expect(restored == .resources(.loaded([])))
      #expect(connections.count == 2)
    }

    @Test("The extension writes its logs into the file the app passes")
    func exportLogs() async throws {
      let listener = NSXPCListener.anonymous()
      let service = echoServer(listener)
      defer { withExtendedLifetime(service) { listener.invalidate() } }
      let transport = XPCTransport { NSXPCConnection(listenerEndpoint: listener.endpoint) }

      let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).zip")
      #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
      defer { try? FileManager.default.removeItem(at: url) }
      try await transport.exportLogs(to: FileHandle(forWritingTo: url))

      #expect(try Data(contentsOf: url) == Data("logs".utf8))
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
