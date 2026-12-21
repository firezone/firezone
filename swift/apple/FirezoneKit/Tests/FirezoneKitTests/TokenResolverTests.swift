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
    @Test("The token of the user on the console wins over the machine token")
    func userToken() async throws {
      let agents = KeychainAgents()
      defer { agents.stop() }
      let resolver = TokenResolver(
        keychainAgents: agents.server, machineToken: SystemKeychain(token: "machine").location)

      let agent = try agents.newClient(location: userKeychain(token: "user"))
      await agent.setActive(true)

      let resolved = resolver.resolve()
      #expect(resolved?.0.description == "user")
      #expect(resolved?.1 == .user(getuid()))
    }

    @Test("Without a token of the user on the console, the machine token is used")
    func userWithoutToken() async throws {
      let agents = KeychainAgents()
      defer { agents.stop() }
      let resolver = TokenResolver(
        keychainAgents: agents.server, machineToken: SystemKeychain(token: "machine").location)

      let agent = agents.newClient()
      await agent.setActive(true)

      let resolved = resolver.resolve()
      #expect(resolved?.0.description == "machine")
      #expect(resolved?.1 == .machine)
    }

    @Test("When the user's keychain fails, the machine token is used")
    func userKeychainError() async throws {
      let agents = KeychainAgents()
      defer { agents.stop() }
      let resolver = TokenResolver(
        keychainAgents: agents.server, machineToken: SystemKeychain(token: "machine").location)

      let keychain = FakeKeychain()
      keychain.failLoading(with: errSecInteractionNotAllowed)
      let location = Token.Location(service: "test", keychain: keychain)
      let agent = agents.newClient(location: location)
      await agent.setActive(true)

      #expect(resolver.resolve()?.1 == .machine)
    }

    @Test("Without anyone on the console, the machine token is used without waiting")
    func nobodyOnConsole() {
      let agents = KeychainAgents(someoneIsOnConsole: { false })
      defer { agents.stop() }
      let resolver = TokenResolver(
        keychainAgents: agents.server, machineToken: SystemKeychain(token: "machine").location)

      var resolved: (Token, TokenResolver.Source)?
      let elapsed = ContinuousClock().measure { resolved = resolver.resolve() }

      #expect(resolved?.1 == .machine)
      #expect(elapsed < .seconds(1))
    }

    @Test("A System keychain item without sign-in settings is the machine token")
    func provisionedToken() throws {
      let agents = KeychainAgents(someoneIsOnConsole: { false })
      defer { agents.stop() }
      let resolver = TokenResolver(
        keychainAgents: agents.server, machineToken: SystemKeychain(token: "provisioned").location)

      let (token, source) = try #require(resolver.resolve())

      #expect(token.description == "provisioned")
      #expect(token.signInSettings == nil)
      #expect(source == .machine)
    }

    @Test("Deleting a rejected user token keeps the machine token")
    func deleteUserToken() async throws {
      let agents = KeychainAgents()
      defer { agents.stop() }
      let keychain = SystemKeychain(token: "machine")
      let resolver = TokenResolver(keychainAgents: agents.server, machineToken: keychain.location)

      let agent = try agents.newClient(location: userKeychain(token: "user"))
      await agent.setActive(true)

      resolver.delete(from: .user(getuid()), rejected: true)
      #expect(keychain.hasToken)
      #expect(resolver.resolve()?.1 == .machine)
    }

    @Test("The machine token is deleted only once rejected")
    func deleteMachineToken() {
      let agents = KeychainAgents()
      defer { agents.stop() }
      let keychain = SystemKeychain(token: "machine")
      let resolver = TokenResolver(keychainAgents: agents.server, machineToken: keychain.location)

      resolver.delete(from: .machine, rejected: false)
      #expect(keychain.hasToken)

      resolver.delete(from: .machine, rejected: true)
      #expect(!keychain.hasToken)
    }

    @Test("Without any token, there is nothing to resolve")
    func noToken() async throws {
      let agents = KeychainAgents()
      defer { agents.stop() }
      let resolver = TokenResolver(
        keychainAgents: agents.server, machineToken: SystemKeychain(token: nil).location)

      let agent = agents.newClient()
      await agent.setActive(true)

      #expect(resolver.resolve()?.1 == nil)
    }
  }

  /// A user's keychain holding `token`.
  private func userKeychain(token: String) throws -> Token.Location {
    let location = Token.Location(service: "test", keychain: FakeKeychain())
    try Token(token)?.save(to: location)
    return location
  }

  /// The System keychain, holding the item a provisioning script writes with
  /// `security add-generic-password -l <label> -a <account> -s <service> -D <description>
  /// -w <token>`.
  private struct SystemKeychain {
    static let service = "test.app-group"
    private let keychain = FakeKeychain()

    init(token: String?) {
      guard let token else { return }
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
        kSecAttrService: Self.service,
        kSecAttrDescription: description,
        kSecValueData: Data(token.utf8),
      ]
      _ = keychain.add(item as CFDictionary, nil)
    }

    var location: Token.Location { .system(service: Self.service, keychain: keychain) }

    var hasToken: Bool { (try? Token.load(from: location)) != nil }
  }
#endif
