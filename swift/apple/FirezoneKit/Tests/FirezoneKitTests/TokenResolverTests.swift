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

  @Suite("Token resolver", .timeLimit(.minutes(1)))
  struct TokenResolverTests {
    @Test("The token of the user on the console wins over the machine token")
    func userToken() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }
      let resolver = SystemKeychain(token: "machine").resolver(server)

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
      let resolver = SystemKeychain(token: "machine").resolver(server)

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
      let resolver = SystemKeychain(token: "machine").resolver(server)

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
      let resolver = SystemKeychain(token: "machine").resolver(server)

      var resolved: (Token, TokenResolver.Source)?
      let elapsed = ContinuousClock().measure { resolved = resolver.resolve() }

      #expect(resolved?.1 == .machine)
      #expect(elapsed < .seconds(1))
    }

    @Test("A System keychain item without sign-in settings is the machine token")
    func provisionedToken() throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener, someoneIsOnConsole: { false })
      defer { listener.invalidate() }
      let resolver = SystemKeychain(token: "provisioned").resolver(server)

      let (token, source) = try #require(resolver.resolve())

      #expect(token.description == "provisioned")
      #expect(token.signInSettings == nil)
      #expect(source == .machine)
    }

    @Test("Deleting a rejected user token keeps the machine token")
    func deleteUserToken() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }
      let keychain = SystemKeychain(token: "machine")
      let resolver = keychain.resolver(server)

      let agent = connect(to: listener, token: Token("user"))
      try await setActive(true, on: agent)

      resolver.delete(from: .user(getuid()), rejected: true)
      #expect(!keychain.isEmpty)
      #expect(resolver.resolve()?.1 == .machine)

      agent.invalidate()
    }

    @Test("The machine token is deleted only once rejected")
    func deleteMachineToken() {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }
      let keychain = SystemKeychain(token: "machine")
      let resolver = keychain.resolver(server)

      resolver.delete(from: .machine, rejected: false)
      #expect(!keychain.isEmpty)

      resolver.delete(from: .machine, rejected: true)
      #expect(keychain.isEmpty)
    }

    @Test("Without any token, there is nothing to resolve")
    func noToken() async throws {
      let listener = NSXPCListener.anonymous()
      let server = KeychainAgentServer(listener: listener)
      defer { listener.invalidate() }
      let resolver = SystemKeychain(token: nil).resolver(server)

      let agent = connect(to: listener)
      try await setActive(true, on: agent)

      #expect(resolver.resolve()?.1 == nil)

      agent.invalidate()
    }
  }

  /// The System keychain, holding the item a provisioning script writes with
  /// `security add-generic-password -l <label> -a <account> -s <service> -D <description>
  /// -w <token>`, and answering the keychain calls the way `SecItemCopyMatching` and
  /// `SecItemDelete` do.
  private final class SystemKeychain: @unchecked Sendable {
    static let service = "test.app-group"
    private static let returnKeys: Set<String> = [
      kSecReturnPersistentRef as String, kSecReturnData as String,
      kSecReturnAttributes as String,
    ]

    private let lock = NSLock()
    private var items: [Data: [String: Any]] = [:]

    init(token: String?) {
      guard let token else { return }
      #if DEBUG
        let (label, account, description) =
          ("Firezone token (debug)", "1 (debug)", "Firezone access token (debug)")
      #else
        let (label, account, description) = ("Firezone token", "1", "Firezone access token")
      #endif
      items[Data(UUID().uuidString.utf8)] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrLabel as String: label,
        kSecAttrAccount as String: account,
        kSecAttrService as String: Self.service,
        kSecAttrDescription as String: description,
        kSecValueData as String: Data(token.utf8),
      ]
    }

    var isEmpty: Bool { lock.withLock { items.isEmpty } }

    func resolver(_ server: KeychainAgentServer) -> TokenResolver {
      TokenResolver(
        keychainAgents: server, service: Self.service,
        systemKeychain: Keychain.Items(
          copyMatching: { self.copyMatching($0, $1) }, delete: { self.delete($0) }))
    }

    private func copyMatching(
      _ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?
    ) -> OSStatus {
      let query = query as NSDictionary as? [String: Any] ?? [:]
      return lock.withLock {
        if let ref = query[kSecValuePersistentRef as String] as? Data {
          guard let item = items[ref] else { return errSecItemNotFound }
          result?.pointee = item as NSDictionary
          return errSecSuccess
        }
        let match = items.first { _, item in
          query.allSatisfy { key, value in
            Self.returnKeys.contains(key) || (item[key] as? NSObject)?.isEqual(value) == true
          }
        }
        guard let ref = match?.key else { return errSecItemNotFound }
        result?.pointee = ref as NSData
        return errSecSuccess
      }
    }

    private func delete(_ query: CFDictionary) -> OSStatus {
      let query = query as NSDictionary as? [String: Any] ?? [:]
      guard let ref = query[kSecValuePersistentRef as String] as? Data else {
        return errSecParam
      }
      return lock.withLock {
        items.removeValue(forKey: ref) == nil ? errSecItemNotFound : errSecSuccess
      }
    }
  }
#endif
