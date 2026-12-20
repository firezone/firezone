//
//  Keychain.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation

public enum KeychainError: Error {
  case securityError(OSStatus)
  case appleSecError(call: String, status: OSStatus)
  case nilResultFromAppleSecCall(call: String)
  case resultFromAppleSecCallIsInvalid(call: String)
  case unableToFindSavedItem
  case unableToGetAppGroupIdFromInfoPlist
  case unableToFormExtensionPath
  case unableToGetPluginsPath
}

public enum Keychain {
  public typealias PersistentRef = Data

  enum Result: Int32 {
    case success = 0
    case itemNotFound = -25300
  }

  /// The keychain calls, which tests replace.
  struct Items: Sendable {
    var copyMatching: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = {
      SecItemCopyMatching($0, $1)
    }
    var delete: @Sendable (CFDictionary) -> OSStatus = { SecItemDelete($0) }
  }

  static func loadAttributes(persistentRef: PersistentRef, in items: Items) -> [String: Any] {
    let query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecValuePersistentRef: persistentRef,
      kSecReturnData: true,
      kSecReturnAttributes: true,
    ]

    var result: CFTypeRef?
    let status = items.copyMatching(query as CFDictionary, &result)

    guard status == Result.success.rawValue else { return [:] }

    return result as? [String: Any] ?? [:]
  }

  static func search(query: [CFString: Any], in items: Items) -> PersistentRef? {
    let query = query.merging([
      kSecClass: kSecClassGenericPassword,
      kSecReturnPersistentRef: true,
    ]) { (_, new) in new }

    var result: CFTypeRef?
    let status = items.copyMatching(query as CFDictionary, &result)

    guard status == Result.success.rawValue,
      let persistentRef = result as? Data
    else {
      return nil
    }

    return persistentRef
  }

  static func delete(persistentRef: PersistentRef, in items: Items) throws {
    let query = [kSecValuePersistentRef: persistentRef] as [CFString: Any]
    let status = items.delete(query as CFDictionary)

    guard status == Result.success.rawValue || status == Result.itemNotFound.rawValue
    else {
      throw KeychainError.appleSecError(call: "SecItemDelete", status: status)
    }
  }
}
