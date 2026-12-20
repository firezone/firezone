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

  private static func query(service: String = BundleHelper.appGroupId) -> [CFString: Any] {
    [
      kSecAttrLabel: label,
      kSecAttrAccount: account,
      kSecAttrService: service,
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

  #if os(macOS)
    /// The System keychain item, a token provisioned for the whole machine.
    static func loadFromSystemKeychain(service: String, items: Keychain.Items) throws -> Token? {
      try loadItem(service: service, items: items)
    }

    static func deleteFromSystemKeychain(service: String, items: Keychain.Items) throws {
      try deleteItem(service: service, items: items)
    }
  #endif

  // TODO: Remove this migration code once most users have signed in with a version
  // that keeps the token in the shared group.
  #if os(iOS)
    /// The tunnel's own item of older versions.
    public static func loadFromLegacyTunnelKeychain() throws -> Token? { try loadItem() }

    public static func deleteFromLegacyTunnelKeychain() throws { try deleteItem() }
  #endif

  private static func loadItem(
    service: String = BundleHelper.appGroupId, items: Keychain.Items = Keychain.Items()
  ) throws -> Token? {
    guard let tokenRef = Keychain.search(query: query(service: service), in: items)
    else { return nil }

    return try Token(
      keychainAttributes: Keychain.loadAttributes(persistentRef: tokenRef, in: items))
  }

  private static func deleteItem(
    service: String = BundleHelper.appGroupId, items: Keychain.Items = Keychain.Items()
  ) throws {
    guard let tokenRef = Keychain.search(query: query(service: service), in: items)
    else { return }

    try Keychain.delete(persistentRef: tokenRef, in: items)
  }

  /// The token of the signed-in user, in the keychain access group named after the app group:
  /// on iOS the app shares it with the tunnel, on macOS the app and CLI share it with the
  /// keychain agent of the same macOS user.
  private static var userKeychainQuery: [CFString: Any] {
    query().merging([
      kSecClass: kSecClassGenericPassword,
      kSecUseDataProtectionKeychain: true,
      kSecAttrAccessGroup: BundleHelper.appGroupId,
    ]) { (_, new) in new }
  }

  /// Replaces the signed-in user's token with `token`.
  public static func saveToUserKeychain(_ token: Token) throws {
    do {
      try deleteFromUserKeychain()

      var query = userKeychainQuery
      query[kSecValueData] = token.data
      query[kSecAttrGeneric] = try token.signInSettings.map {
        try PropertyListEncoder().encode($0)
      }
      let status = SecItemAdd(query as CFDictionary, nil)
      guard status == errSecSuccess else {
        throw KeychainError.appleSecError(call: "SecItemAdd", status: status)
      }
    } catch {
      throw SaveError(underlying: error)
    }
  }

  struct SaveError: LocalizedError {
    let underlying: any Error

    var errorDescription: String? {
      "Could not save the sign-in token to the keychain: \(underlying)"
    }
  }

  public static func loadFromUserKeychain() throws -> Token? {
    var query = userKeychainQuery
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

  public static func deleteFromUserKeychain() throws {
    let status = SecItemDelete(userKeychainQuery as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw KeychainError.appleSecError(call: "SecItemDelete", status: status)
    }
  }
}
