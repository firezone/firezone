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

protocol Keychain: Sendable {
  func add(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
  func update(_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus
  func copyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
  func delete(_ query: CFDictionary) -> OSStatus
}

struct SecurityKeychain: Keychain {
  func add(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    SecItemAdd(attributes, result)
  }

  func update(_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus {
    SecItemUpdate(query, attributesToUpdate)
  }

  func copyMatching(
    _ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?
  ) -> OSStatus {
    SecItemCopyMatching(query, result)
  }

  func delete(_ query: CFDictionary) -> OSStatus {
    SecItemDelete(query)
  }
}

extension Keychain {
  func add(query: [CFString: Any]) throws {
    let status = add(query as CFDictionary, nil)

    guard status == errSecSuccess
    else {
      throw KeychainError.appleSecError(call: "SecItemAdd", status: status)
    }
  }

  func update(
    query: [CFString: Any],
    attributesToUpdate: [CFString: Any]
  ) throws {
    let status = update(query as CFDictionary, attributesToUpdate as CFDictionary)

    guard status == errSecSuccess
    else {
      throw KeychainError.appleSecError(call: "SecItemUpdate", status: status)
    }
  }

  func loadAttributes(persistentRef: Data) -> [String: Any] {
    let query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecValuePersistentRef: persistentRef,
      kSecReturnData: true,
      kSecReturnAttributes: true,
    ]

    var result: CFTypeRef?
    let status = copyMatching(query as CFDictionary, &result)

    guard status == errSecSuccess else { return [:] }

    return result as? [String: Any] ?? [:]
  }

  func search(query: [CFString: Any]) -> Data? {
    let query = query.merging([
      kSecClass: kSecClassGenericPassword,
      kSecReturnPersistentRef: true,
    ]) { (_, new) in new }

    var result: CFTypeRef?
    let status = copyMatching(query as CFDictionary, &result)

    guard status == errSecSuccess,
      let persistentRef = result as? Data
    else {
      return nil
    }

    return persistentRef
  }

  func delete(persistentRef: Data) throws {
    let query = [kSecValuePersistentRef: persistentRef] as [CFString: Any]
    let status = delete(query as CFDictionary)

    guard status == errSecSuccess || status == errSecItemNotFound
    else {
      throw KeychainError.appleSecError(call: "SecItemDelete", status: status)
    }
  }
}
