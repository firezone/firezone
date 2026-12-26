//
//  FakeKeychain.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if DEBUG
  import Foundation

  /// Keeps items in memory and answers the keychain calls the way the Security framework does.
  ///
  /// macOS behaviour that no test checks against the real thing:
  /// - Any caller can use any access group. The real keychain refuses a process whose
  ///   entitlements do not name the group.
  /// - Items are always readable. Real ones can be locked, or need the user's consent.
  /// - Adding an item twice keeps both. The real call fails with `errSecDuplicateItem`.
  /// - A load returns all attributes of the item, whatever the query asks for.
  final class FakeKeychain: Keychain, @unchecked Sendable {
    private static let returnKeys: Set<String> = [
      kSecReturnData as String, kSecReturnAttributes as String,
    ]

    private let lock = NSLock()
    private var items: [[String: Any]] = []
    private var addStatus = errSecSuccess
    private var copyMatchingStatus = errSecSuccess

    /// Makes every following add fail with `status`.
    func failAdding(with status: OSStatus) {
      lock.withLock { addStatus = status }
    }

    /// Makes every following load fail with `status`.
    func failLoading(with status: OSStatus) {
      lock.withLock { copyMatchingStatus = status }
    }

    func add(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
      let attributes = attributes as? [String: Any] ?? [:]
      return lock.withLock {
        guard addStatus == errSecSuccess else { return addStatus }
        items.append(attributes)
        return errSecSuccess
      }
    }

    func copyMatching(
      _ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?
    ) -> OSStatus {
      let query = query as? [String: Any] ?? [:]
      return lock.withLock {
        guard copyMatchingStatus == errSecSuccess else { return copyMatchingStatus }
        guard let item = items.first(where: { Self.matches($0, query) }) else {
          return errSecItemNotFound
        }
        result?.pointee = item as CFDictionary
        return errSecSuccess
      }
    }

    func delete(_ query: CFDictionary) -> OSStatus {
      let query = query as? [String: Any] ?? [:]
      return lock.withLock {
        let before = items.count
        items.removeAll { Self.matches($0, query) }
        return items.count == before ? errSecItemNotFound : errSecSuccess
      }
    }

    private static func matches(_ item: [String: Any], _ query: [String: Any]) -> Bool {
      query.allSatisfy { key, value in
        returnKeys.contains(key) || (item[key] as? NSObject)?.isEqual(value) == true
      }
    }
  }
#endif
