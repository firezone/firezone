//
//  KeychainAgentServerTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import Testing

  @testable import FirezoneKit

  @Suite("Keychain agent server", .timeLimit(.minutes(1)))
  struct KeychainAgentServerTests {
    @Test("A new session that becomes active before the old one resigns stays active")
    func activeBeforeResign() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }

      let old = connect(to: listener)
      let new = connect(to: listener)
      #expect(server.activeUserID == nil)

      try await setActive(true, on: old)
      try await setActive(true, on: new)
      try await setActive(false, on: old)
      #expect(server.activeUserID == getuid())

      try await setActive(false, on: new)
      #expect(server.activeUserID == nil)

      old.invalidate()
      new.invalidate()
    }

    @Test("A new session that becomes active after the old one resigns is active")
    func resignBeforeActive() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }

      let old = connect(to: listener)
      let new = connect(to: listener)

      try await setActive(true, on: old)
      try await setActive(false, on: old)
      #expect(server.activeUserID == nil)

      try await setActive(true, on: new)
      #expect(server.activeUserID == getuid())

      old.invalidate()
      new.invalidate()
    }

    @Test("An agent that disconnects is no longer active")
    func disconnect() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }

      let agent = connect(to: listener)
      try await setActive(true, on: agent)
      #expect(server.activeUserID == getuid())

      agent.invalidate()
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
      let signedIn = connect(to: listener, location: location)
      let signedOut = connect(to: listener)
      try await setActive(true, on: signedOut)
      #expect(try server.activeToken() == nil)

      try await setActive(true, on: signedIn)
      #expect(try server.activeToken()?.token.description == "the-token")

      signedIn.invalidate()
      signedOut.invalidate()
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
      while !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }
  }
#endif
