//
//  TokenTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
import Security
import Testing

@testable import FirezoneKit

@Suite("Token")
struct TokenTests {
  @Test(
    "legacy Keychain tokens without sign-in metadata remain readable",
    arguments: [nil, Data()] as [Data?])
  func loadsLegacyToken(metadata: Data?) throws {
    var attributes: [String: Any] = [kSecValueData as String: Data("legacy-token".utf8)]
    attributes[kSecAttrGeneric as String] = metadata

    let token = try #require(try Token(keychainAttributes: attributes))

    #expect(token.description == "legacy-token")
    #expect(token.signInSettings == nil)
  }

  @Test("load returns nil when no token is saved")
  func loadsNothing() throws {
    let location = Token.Location(service: "test", keychain: FakeKeychain())

    #expect(try Token.load(from: location) == nil)
  }

  @Test("a saved token loads back with its sign-in settings")
  func roundTrips() throws {
    let location = Token.Location(service: "test", keychain: FakeKeychain())
    var token = try #require(Token("token"))
    token.signInSettings = Self.signInSettings
    try token.save(to: location)

    let loaded = try #require(try Token.load(from: location))

    #expect(loaded.description == "token")
    #expect(loaded.signInSettings == Self.signInSettings)
  }

  @Test("saving replaces the previous token")
  func replaces() throws {
    let location = Token.Location(service: "test", keychain: FakeKeychain())
    try #require(Token("first")).save(to: location)
    try #require(Token("second")).save(to: location)

    let loaded = try #require(try Token.load(from: location))

    #expect(loaded.description == "second")
    #expect(loaded.signInSettings == nil)
  }

  @Test("delete removes the token")
  func deletes() throws {
    let location = Token.Location(service: "test", keychain: FakeKeychain())
    try #require(Token("token")).save(to: location)

    try Token.delete(from: location)

    #expect(try Token.load(from: location) == nil)
  }

  @Test("save throws when the keychain refuses the item")
  func saveFails() throws {
    let keychain = FakeKeychain()
    keychain.failAdding(with: errSecWrPerm)
    let token = try #require(Token("token"))

    #expect(throws: Token.SaveError.self) {
      try token.save(to: Token.Location(service: "test", keychain: keychain))
    }
  }

  private static let signInSettings = SignInSettings(
    accountSlug: "acme", authURL: "https://app.example.com", apiURL: "wss://api.example.com")
}
