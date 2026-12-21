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

  public static func load(from location: Location) throws -> Token? {
    var query = location.query
    query[kSecReturnData] = true
    query[kSecReturnAttributes] = true
    var result: CFTypeRef?
    let status = location.keychain.copyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let attributes = result as? [String: Any] else {
      throw KeychainError.appleSecError(call: "SecItemCopyMatching", status: status)
    }
    return try Token(keychainAttributes: attributes)
  }

  /// Replaces the token in `location` with this one.
  public func save(to location: Location) throws {
    do {
      try Token.delete(from: location)

      var query = location.query
      query[kSecValueData] = data
      query[kSecAttrGeneric] = try signInSettings.map { try PropertyListEncoder().encode($0) }
      let status = location.keychain.add(query as CFDictionary, nil)
      guard status == errSecSuccess else {
        throw KeychainError.appleSecError(call: "SecItemAdd", status: status)
      }
    } catch {
      throw SaveError(underlying: error)
    }
  }

  public static func delete(from location: Location) throws {
    let status = location.keychain.delete(location.query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw KeychainError.appleSecError(call: "SecItemDelete", status: status)
    }
  }

  struct SaveError: LocalizedError {
    let underlying: any Error

    var errorDescription: String? {
      "Could not save the sign-in token to the keychain: \(underlying)"
    }
  }

  /// Where in the keychain a token is kept.
  public struct Location: Equatable {
    fileprivate let query: [CFString: Any]
    fileprivate let keychain: any Keychain

    /// The same location is the same keychain item, whichever keychain answers for it.
    public static func == (lhs: Location, rhs: Location) -> Bool {
      CFEqual(lhs.query as CFDictionary, rhs.query as CFDictionary)
    }

    private init(service: String, extra: [CFString: Any] = [:], keychain: any Keychain) {
      query = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrLabel: Token.label,
        kSecAttrAccount: Token.account,
        kSecAttrService: service,
        kSecAttrDescription: Token.description,
      ].merging(extra) { _, new in new }
      self.keychain = keychain
    }

    /// The signed-in user's token, in the keychain access group named after the app group:
    /// on iOS the app shares it with the tunnel, on macOS the app and CLI share it with the
    /// keychain agent of the same macOS user.
    public static var user: Location {
      user(appGroup: BundleHelper.appGroupId, keychain: SecurityKeychain())
    }

    static func user(appGroup: String, keychain: any Keychain) -> Location {
      Location(
        service: appGroup,
        extra: [
          kSecUseDataProtectionKeychain: true,
          kSecAttrAccessGroup: appGroup,
        ],
        keychain: keychain)
    }

    #if os(macOS)
      /// The System keychain item, a token provisioned for the whole machine.
      static func system(service: String, keychain: any Keychain) -> Location {
        Location(service: service, keychain: keychain)
      }
    #endif

    // TODO: Remove this migration code once most users have signed in with a version
    // that keeps the token in the shared group.
    #if os(iOS)
      /// The tunnel's own item of older versions.
      public static var legacy: Location {
        Location(service: BundleHelper.appGroupId, keychain: SecurityKeychain())
      }
    #endif
  }
}
