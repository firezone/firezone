//
//  Token.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//
//  Convenience wrapper for working with our auth token stored in the Keychain.

import Foundation

public struct Token: Codable, CustomStringConvertible, Sendable {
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
    guard let tokenRef = Keychain.search(query: query)
    else { return }

    try Keychain.delete(persistentRef: tokenRef)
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

    if let existingRef = Keychain.search(query: Token.query) {
      let updateQuery = Token.query.merging([
        kSecClass: kSecClassGenericPassword
      ]) { (_, new) in new }

      do {
        try Keychain.update(
          query: updateQuery,
          attributesToUpdate: attributes
        )
        return
      } catch let error as KeychainError {
        // If update fails due to permissions (item owned by different code signature),
        // delete the old item and add a fresh one
        if case .appleSecError("SecItemUpdate", errSecWrPerm) = error {
          try Keychain.delete(persistentRef: existingRef)
        } else {
          throw error
        }
      }
    }

    let query = Token.query.merging(attributes) { (_, new) in new }
      .merging([kSecClass: kSecClassGenericPassword]) { (_, new) in new }

    try Keychain.add(query: query)
  }

  // Attempt to load token from Keychain
  public static func load() throws -> Token? {

    guard let tokenRef = Keychain.search(query: query)
    else { return nil }

    return try Token(keychainAttributes: Keychain.loadAttributes(persistentRef: tokenRef))
  }
}

/// The token of the signed-in user, in the keychain access group named after the app group:
/// on iOS the app shares it with the tunnel, on macOS the app and CLI share it with the
/// keychain agent of the same macOS user. `save()`, `load()` and `delete()` reach the item
/// of older versions: in the System keychain on macOS, in the tunnel's own group on iOS.
extension Token {
  private static var userQuery: [CFString: Any] {
    query.merging([
      kSecClass: kSecClassGenericPassword,
      kSecUseDataProtectionKeychain: true,
      kSecAttrAccessGroup: BundleHelper.appGroupId,
    ]) { (_, new) in new }
  }

  /// Replaces the signed-in user's token with `token`, or deletes it for `nil`.
  public static func saveForUser(_ token: Token?) throws {
    try deleteForUser()
    guard let token else { return }

    var query = userQuery
    query[kSecValueData] = token.data
    query[kSecAttrGeneric] = try token.signInSettings.map {
      try PropertyListEncoder().encode($0)
    }
    let status = SecItemAdd(query as CFDictionary, nil)
    guard status == errSecSuccess else {
      throw KeychainError.appleSecError(call: "SecItemAdd", status: status)
    }
  }

  public static func loadForUser() throws -> Token? {
    var query = userQuery
    query[kSecReturnData] = true
    query[kSecReturnAttributes] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let attributes = result as? [String: Any] else {
      throw KeychainError.appleSecError(call: "SecItemCopyMatching", status: status)
    }
    return try Token(keychainAttributes: attributes)
  }

  public static func deleteForUser() throws {
    let status = SecItemDelete(userQuery as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw KeychainError.appleSecError(call: "SecItemDelete", status: status)
    }
  }
}
