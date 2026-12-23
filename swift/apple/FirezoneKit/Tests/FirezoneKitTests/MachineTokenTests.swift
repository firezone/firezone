//
//  MachineTokenTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import Security
  import Testing
  import os

  @testable import FirezoneKit

  @Suite("Machine token")
  struct MachineTokenTests {
    @Test("Only root may save the machine token, and only as the app")
    func peer() {
      #expect(Peer(connectingAs: 0) == .app)
      #expect(Peer(connectingAs: 501) == .keychainAgent)
    }

    @Test("A saved token keeps its sign-in settings", arguments: [true, false])
    func save(userHasToken: Bool) throws {
      let location = Token.Location(service: "test", keychain: FakeKeychain())
      var token = try #require(Token("machine"))
      token.signInSettings = SignInSettings(
        accountSlug: "acme", authURL: "https://auth.example.com", apiURL: "wss://api.example.com")

      let reply = try save(token, to: location, userHasToken: userHasToken)

      #expect(reply.error == nil)
      #expect(reply.userHasToken == userHasToken)
      let saved = try #require(try Token.load(from: location))
      #expect(saved.description == "machine")
      #expect(saved.signInSettings == token.signInSettings)
    }

    @Test("Data that is no token is refused and keeps the saved token")
    func invalid() throws {
      let location = Token.Location(service: "test", keychain: FakeKeychain())
      try Token("machine")?.save(to: location)

      let reply = try save(Data("garbage".utf8), to: location)

      #expect(reply.error != nil)
      #expect(try Token.load(from: location)?.description == "machine")
    }

    private typealias Reply = (userHasToken: Bool, error: NSError?)

    private func save(
      _ token: Token, to location: Token.Location, userHasToken: Bool
    ) throws -> Reply {
      try save(PropertyListEncoder().encode(token), to: location, userHasToken: userHasToken)
    }

    private func save(
      _ encoded: Data, to location: Token.Location, userHasToken: Bool = false
    ) throws -> Reply {
      let service = MachineTokenService(location: location) { userHasToken }
      let reply = OSAllocatedUnfairLock<Reply?>(uncheckedState: nil)
      service.saveToken(encoded) { userHasToken, error in
        reply.withLockUnchecked { $0 = (userHasToken, error) }
      }
      return try #require(reply.withLockUnchecked { $0 })
    }
  }
#endif
