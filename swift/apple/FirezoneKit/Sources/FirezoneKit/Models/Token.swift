//
//  Token.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//
//  Convenience wrapper for working with our auth token stored in the Keychain.

import Foundation

public struct Token: CustomStringConvertible, Sendable {
  #if DEBUG
    private static let label = "Firezone token (debug)"
    private static let account = "1 (debug)"
    private static let description = "Firezone access token (debug)"
  #else
    private static let label = "Firezone token"
    private static let account = "1"
    private static let description = "Firezone access token"
  #endif

  private static var query: [CFString: Any] {
    [
      kSecAttrLabel: label,
      kSecAttrAccount: account,
      kSecAttrService: BundleHelper.appGroupId,
      kSecAttrDescription: description,
    ]
  }

  private static let keychain = SecurityKeychain()

  private var data: Data
  public var signInSettings: SignInSettings?

  // TODO: refactor to avoid force unwrapping
  // swiftlint:disable:next force_unwrapping
  public var description: String { String(data: data, encoding: .utf8)! }

  public init?(_ tokenString: String?) {
    guard let tokenString = tokenString,
      let data = tokenString.data(using: .utf8)
    else { return nil }

    self.data = data
  }

  init?(keychainAttributes: [String: Any]) throws {
    guard let data = keychainAttributes[kSecValueData as String] as? Data else { return nil }
    self.data = data

    if let encoded = keychainAttributes[kSecAttrGeneric as String] as? Data, !encoded.isEmpty {
      signInSettings = try PropertyListDecoder().decode(SignInSettings.self, from: encoded)
    }
  }

  public static func delete() throws {
    guard let tokenRef = keychain.search(query: query)
    else { return }

    try keychain.delete(persistentRef: tokenRef)
  }

  // Upsert token to Keychain
  public func save() throws {
    let metadata = try signInSettings.map {
      try PropertyListEncoder().encode($0)
    }
    let attributes: [CFString: Any] = [
      kSecValueData: data,
      kSecAttrGeneric: metadata ?? Data(),
    ]

    if let existingRef = Token.keychain.search(query: Token.query) {
      let updateQuery = Token.query.merging([
        kSecClass: kSecClassGenericPassword
      ]) { (_, new) in new }

      do {
        try Token.keychain.update(
          query: updateQuery,
          attributesToUpdate: attributes
        )
        return
      } catch let error as KeychainError {
        // If update fails due to permissions (item owned by different code signature),
        // delete the old item and add a fresh one
        if case .appleSecError("SecItemUpdate", errSecWrPerm) = error {
          try Token.keychain.delete(persistentRef: existingRef)
        } else {
          throw error
        }
      }
    }

    let query = Token.query.merging(attributes) { (_, new) in new }
      .merging([kSecClass: kSecClassGenericPassword]) { (_, new) in new }

    try Token.keychain.add(query: query)
  }

  // Attempt to load token from Keychain
  public static func load() throws -> Token? {

    guard let tokenRef = keychain.search(query: query)
    else { return nil }

    return try Token(keychainAttributes: keychain.loadAttributes(persistentRef: tokenRef))
  }
}
