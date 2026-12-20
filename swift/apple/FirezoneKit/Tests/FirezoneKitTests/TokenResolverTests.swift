//
//  TokenResolverTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import Testing
  import os

  @testable import FirezoneKit

  @Suite("Token resolver", .timeLimit(.minutes(1)))
  struct TokenResolverTests {
    @Test("The token of the user on the console wins over the machine token")
    func userToken() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }
      let resolver = SystemKeychain(token: Token("machine")).resolver(server)

      let agent = connect(to: listener, token: Token("user"))
      try await setActive(true, on: agent)

      let resolved = resolver.resolve()
      #expect(resolved?.0.description == "user")
      #expect(resolved?.1 == .user(getuid()))

      agent.invalidate()
    }

    @Test("Without a token of the user on the console, the machine token is used")
    func userWithoutToken() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }
      let resolver = SystemKeychain(token: Token("machine")).resolver(server)

      let agent = connect(to: listener)
      try await setActive(true, on: agent)

      let resolved = resolver.resolve()
      #expect(resolved?.0.description == "machine")
      #expect(resolved?.1 == .machine)

      agent.invalidate()
    }

    @Test("When the user's keychain fails, the machine token is used")
    func userKeychainError() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }
      let resolver = SystemKeychain(token: Token("machine")).resolver(server)

      let agent = connect(to: listener, token: Token("user"), failing: true)
      try await setActive(true, on: agent)

      #expect(resolver.resolve()?.1 == .machine)

      agent.invalidate()
    }

    @Test("Without anyone on the console, the machine token is used without waiting")
    func nobodyOnConsole() {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener, someoneIsOnConsole: { false })
      defer { listener.invalidate() }
      let resolver = SystemKeychain(token: Token("machine")).resolver(server)

      var resolved: (Token, TokenResolver.Source)?
      let elapsed = ContinuousClock().measure { resolved = resolver.resolve() }

      #expect(resolved?.1 == .machine)
      #expect(elapsed < .seconds(1))
    }

    @Test("Deleting a rejected user token keeps the machine token")
    func deleteUserToken() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }
      let keychain = SystemKeychain(token: Token("machine"))
      let resolver = keychain.resolver(server)

      let agent = connect(to: listener, token: Token("user"))
      try await setActive(true, on: agent)

      resolver.delete(from: .user(getuid()), rejected: true)
      #expect(keychain.token != nil)
      #expect(resolver.resolve()?.1 == .machine)

      agent.invalidate()
    }

    @Test("The machine token is deleted only once rejected")
    func deleteMachineToken() {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }
      let keychain = SystemKeychain(token: Token("machine"))
      let resolver = keychain.resolver(server)

      resolver.delete(from: .machine, rejected: false)
      #expect(keychain.token != nil)

      resolver.delete(from: .machine, rejected: true)
      #expect(keychain.token == nil)
    }

    @Test("Without any token, there is nothing to resolve")
    func noToken() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }
      let resolver = SystemKeychain(token: nil).resolver(server)

      let agent = connect(to: listener)
      try await setActive(true, on: agent)

      #expect(resolver.resolve() == nil)

      agent.invalidate()
    }
  }

  private final class SystemKeychain: Sendable {
    private let stored: OSAllocatedUnfairLock<Token?>

    init(token: Token?) { stored = OSAllocatedUnfairLock(initialState: token) }

    var token: Token? { stored.withLock { $0 } }

    func resolver(_ server: KeychainAgentServer) -> TokenResolver {
      TokenResolver(
        keychainAgents: server,
        loadMachineToken: { self.token },
        deleteMachineToken: { self.stored.withLock { $0 = nil } }
      )
    }
  }
#endif
