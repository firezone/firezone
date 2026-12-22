//
//  KeychainAgentServerTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import Testing
  import os

  @testable import FirezoneKit

  @MainActor
  @Suite("Keychain agent server", .timeLimit(.minutes(1)))
  struct KeychainAgentServerTests {
    @Test("A new session that becomes active before the old one resigns stays active")
    func activeBeforeResign() async throws {
      let agents = KeychainAgents()
      defer { agents.stop() }

      let old = agents.newClient()
      let new = agents.newClient()
      #expect(agents.server.activeUserID == nil)

      await old.setActive(true)
      await new.setActive(true)
      await old.setActive(false)
      #expect(agents.server.activeUserID == getuid())

      await new.setActive(false)
      #expect(agents.server.activeUserID == nil)
    }

    @Test("A new session that becomes active after the old one resigns is active")
    func resignBeforeActive() async throws {
      let agents = KeychainAgents()
      defer { agents.stop() }

      let old = agents.newClient()
      let new = agents.newClient()

      await old.setActive(true)
      await old.setActive(false)
      #expect(agents.server.activeUserID == nil)

      await new.setActive(true)
      #expect(agents.server.activeUserID == getuid())
    }

    @Test("An agent that disconnects is no longer active")
    func disconnect() async throws {
      let agents = KeychainAgents()
      defer { agents.stop() }

      let agent = agents.newClient()
      await agent.setActive(true)
      #expect(agents.server.activeUserID == getuid())

      agent.stop()
      try await waitUntil { agents.server.activeUserID == nil }
    }

    @Test("An agent survives the extension being gone")
    func extensionGone() async {
      let agents = KeychainAgents()
      agents.stop()

      let agent = agents.newClient()
      defer { agent.stop() }

      await agent.setActive(true)
    }

    @Test("The token comes from the agent on the console")
    func activeToken() async throws {
      let agents = KeychainAgents()
      defer { agents.stop() }

      #expect(throws: KeychainAgentError.self) { try agents.server.activeToken() }

      let location = Token.Location(service: "test", keychain: FakeKeychain())
      try Token("the-token")?.save(to: location)
      let signedIn = agents.newClient(location: location)
      let signedOut = agents.newClient()
      await signedOut.setActive(true)
      #expect(try agents.server.activeToken() == nil)

      await signedIn.setActive(true)
      #expect(try agents.server.activeToken()?.token.description == "the-token")
    }

    @Test("The error says why there is no token to ask for")
    func noActiveAgent() async throws {
      let empty = KeychainAgents(someoneIsOnConsole: { false })
      defer { empty.stop() }
      #expect(throws: KeychainAgentError.nobodyOnConsole) { try empty.server.activeToken() }

      let occupied = KeychainAgents(someoneIsOnConsole: { true })
      defer { occupied.stop() }
      #expect(throws: KeychainAgentError.noAgentConnected) { try occupied.server.activeToken() }

      await occupied.newClient().setActive(false)
      #expect(throws: KeychainAgentError.noAgentActive(connectedUserIDs: [getuid()])) {
        try occupied.server.activeToken()
      }
    }

    @Test("The server writes what an agent logged before it was connected")
    func forwardedLogs() async throws {
      let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
      let agents = KeychainAgents(writeLog: { severity, message in
        lines.withLock { $0.append("\(severity) \(message)") }
      })
      defer { agents.stop() }

      agents.newClient().log(.error, "Something broke")

      try await waitUntil { !lines.withLock { $0.isEmpty } }
      #expect(lines.withLock { $0 } == ["error Keychain agent of uid \(getuid()): Something broke"])
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
      while !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }
  }
#endif
