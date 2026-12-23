//
//  TokenResolverTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import Security
  import Testing

  @testable import FirezoneKit

  @MainActor
  @Suite("Token resolver", .timeLimit(.minutes(1)))
  struct TokenResolverTests {
    @Test("When the user's keychain fails, the machine token is used")
    func userKeychainError() async throws {
      let agents = KeychainAgents()
      defer { agents.stop() }
      let resolver = TokenResolver(
        keychainAgents: agents.server, machineToken: try keychain(token: "machine"))

      let failing = FakeKeychain()
      failing.failLoading(with: errSecInteractionNotAllowed)
      let location = Token.Location(service: "test", keychain: failing)
      let agent = agents.newClient(location: location)
      await agent.setActive(true)

      #expect(await resolver.resolve()?.1 == .machine)
    }

    @Test("Without anyone on the console, the machine token is used without waiting")
    func nobodyOnConsole() async throws {
      let agents = KeychainAgents(someoneIsOnConsole: { false })
      defer { agents.stop() }
      let resolver = TokenResolver(
        keychainAgents: agents.server, machineToken: try keychain(token: "machine"))

      var resolved: (Token, TokenResolver.Source)?
      let elapsed = await ContinuousClock().measure { resolved = await resolver.resolve() }

      #expect(resolved?.1 == .machine)
      #expect(elapsed < .seconds(1))
    }

    @Test("When no agent connects in time, the machine token is used")
    func noAgent() async throws {
      let agents = KeychainAgents(someoneIsOnConsole: { true })
      defer { agents.stop() }
      let resolver = TokenResolver(
        keychainAgents: agents.server, machineToken: try keychain(token: "machine"),
        agentTimeout: .milliseconds(50))

      #expect(await resolver.resolve()?.1 == .machine)
    }

    @Test("Without a machine token, the user's token is awaited past the timeout")
    func lateAgent() async throws {
      let agents = KeychainAgents(someoneIsOnConsole: { true })
      defer { agents.stop() }
      let resolver = TokenResolver(
        keychainAgents: agents.server, machineToken: try keychain(token: nil),
        agentTimeout: .milliseconds(50))

      let resolving = Task { await resolver.resolve() }
      try await Task.sleep(for: .milliseconds(200))
      let agent = try agents.newClient(location: keychain(token: "user"))
      await agent.setActive(true)

      #expect(await resolving.value?.0.description == "user")
    }

    @Test("Waiting for the user's token ends when cancelled")
    func cancelled() async throws {
      let agents = KeychainAgents(someoneIsOnConsole: { true })
      defer { agents.stop() }
      let resolver = TokenResolver(
        keychainAgents: agents.server, machineToken: try keychain(token: nil))

      let resolving = Task { await resolver.resolve() }
      resolving.cancel()

      #expect(await resolving.value?.1 == nil)
    }

    @Test("A System keychain item without sign-in settings is the machine token")
    func provisionedToken() async throws {
      let agents = KeychainAgents(someoneIsOnConsole: { false })
      defer { agents.stop() }

      let resolver = TokenResolver(
        keychainAgents: agents.server, machineToken: provisionedKeychain(token: "provisioned"))

      let (token, source) = try #require(await resolver.resolve())

      #expect(token.description == "provisioned")
      #expect(token.signInSettings == nil)
      #expect(source == .machine)
    }

    @Test("The machine token is deleted only once rejected")
    func deleteMachineToken() throws {
      let agents = KeychainAgents()
      defer { agents.stop() }
      let machine = try keychain(token: "machine")
      let resolver = TokenResolver(keychainAgents: agents.server, machineToken: machine)

      resolver.delete(from: .machine, rejected: false)
      #expect(try Token.load(from: machine) != nil)

      resolver.delete(from: .machine, rejected: true)
      #expect(try Token.load(from: machine) == nil)
    }
  }

  /// A keychain holding `token`.
  private func keychain(token: String?) throws -> Token.Location {
    let location = Token.Location(service: "test", keychain: FakeKeychain())
    if let token { try Token(token)?.save(to: location) }
    return location
  }

  /// A keychain holding the item `security add-generic-password -l <label> -a <account>
  /// -s <service> -D <description> -w <token>` writes.
  private func provisionedKeychain(token: String) -> Token.Location {
    #if DEBUG
      let (label, account, description) =
        ("Firezone token (debug)", "1 (debug)", "Firezone access token (debug)")
    #else
      let (label, account, description) = ("Firezone token", "1", "Firezone access token")
    #endif
    let item: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrLabel: label,
      kSecAttrAccount: account,
      kSecAttrService: "test",
      kSecAttrDescription: description,
      kSecValueData: Data(token.utf8),
    ]
    let keychain = FakeKeychain()
    _ = keychain.add(item as CFDictionary, nil)
    return .system(service: "test", keychain: keychain)
  }
#endif
