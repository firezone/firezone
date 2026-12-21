//
//  KeychainAgentServerTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import Testing

  @testable import FirezoneKit

  @MainActor
  @Suite("Keychain agent server", .timeLimit(.minutes(1)))
  struct KeychainAgentServerTests {
    @Test("A new session that becomes active before the old one resigns stays active")
    func activeBeforeResign() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }

      let old = KeychainAgentClient.started(on: listener)
      let new = KeychainAgentClient.started(on: listener)
      #expect(server.activeUserID == nil)

      await old.setActive(true)
      await new.setActive(true)
      await old.setActive(false)
      #expect(server.activeUserID == getuid())

      await new.setActive(false)
      #expect(server.activeUserID == nil)

      old.stop()
      new.stop()
    }

    @Test("A new session that becomes active after the old one resigns is active")
    func resignBeforeActive() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }

      let old = KeychainAgentClient.started(on: listener)
      let new = KeychainAgentClient.started(on: listener)

      await old.setActive(true)
      await old.setActive(false)
      #expect(server.activeUserID == nil)

      await new.setActive(true)
      #expect(server.activeUserID == getuid())

      old.stop()
      new.stop()
    }

    @Test("An agent that disconnects is no longer active")
    func disconnect() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }

      let agent = KeychainAgentClient.started(on: listener)
      await agent.setActive(true)
      #expect(server.activeUserID == getuid())

      agent.stop()
      try await waitUntil { server.activeUserID == nil }
    }

    @Test("The token comes from the agent on the console")
    func activeToken() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }

      #expect(throws: KeychainAgentError.self) { try server.activeToken() }

      let location = Token.Location(service: "test", keychain: FakeKeychain())
      try Token("the-token")?.save(to: location)
      let signedIn = KeychainAgentClient.started(on: listener, location: location)
      let signedOut = KeychainAgentClient.started(on: listener)
      await signedOut.setActive(true)
      #expect(try server.activeToken() == nil)

      await signedIn.setActive(true)
      #expect(try server.activeToken()?.token.description == "the-token")

      signedIn.stop()
      signedOut.stop()
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
      while !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }
  }
#endif
