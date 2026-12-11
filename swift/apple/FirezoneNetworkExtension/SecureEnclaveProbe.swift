//
//  SecureEnclaveProbe.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import CryptoKit
import FirezoneKit
import Foundation
import Security
import SystemConfiguration

/// Probe, not meant to merge.
///
/// Reports whether the macOS system extension (root, sandboxed, no user session) can
/// create, use and reload a Secure Enclave key. Every line it logs starts with `SE-PROBE`.
enum SecureEnclaveProbe {
  private static let message = Data("firezone secure enclave probe".utf8)

  static func run() {
    let consoleUser = SCDynamicStoreCopyConsoleUser(nil, nil, nil) as String? ?? "none"
    report(
      "start: uid=\(getuid()) consoleUser=\(consoleUser) "
        + "uptime=\(Int(ProcessInfo.processInfo.systemUptime))s "
        + "build=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?") "
        + "os=\(ProcessInfo.processInfo.operatingSystemVersionString) "
        + "SecureEnclave.isAvailable=\(SecureEnclave.isAvailable)")

    let folder = SharedAccess.applicationSupportFolderURL
    report("key folder: \(folder?.path ?? "unavailable")")

    cryptoKit("afterFirstUnlock", kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, in: folder)
    cryptoKit("default", nil, in: folder)
    // Raw values of the deprecated `kSecAttrAccessibleAlways` and
    // `kSecAttrAccessibleAlwaysThisDeviceOnly`: naming the constants fails the build.
    cryptoKit("always", "dk" as CFString, in: folder)
    cryptoKit("alwaysThisDeviceOnly", "dku" as CFString, in: folder)

    secKey("ephemeral", permanent: false, dataProtection: false)
    secKey("permanent", permanent: true, dataProtection: false)
    secKey("permanent+dataProtection", permanent: true, dataProtection: true)

    report("done")
  }

  /// Creates a fresh key on every run, and reloads the one persisted by the first run.
  private static func cryptoKit(_ name: String, _ protection: CFString?, in folder: URL?) {
    let tag = "cryptokit[\(name)]"
    var created: SecureEnclave.P256.Signing.PrivateKey?
    var step = "create"

    do {
      let key: SecureEnclave.P256.Signing.PrivateKey
      if let protection {
        key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: accessControl(protection))
      } else {
        key = try SecureEnclave.P256.Signing.PrivateKey()
      }
      created = key
      report("\(tag) create OK: fingerprint=\(fingerprint(key.publicKey.x963Representation))")

      step = "sign"
      let ms = try signAndVerify(key)
      report("\(tag) sign and verify OK in \(ms) ms")
    } catch {
      report("\(tag) \(step) FAILED: \(describe(error))")
    }

    guard let file = folder?.appendingPathComponent("se-probe-\(name).key") else { return }

    if FileManager.default.fileExists(atPath: file.path) {
      step = "reload"
      do {
        let key = try SecureEnclave.P256.Signing.PrivateKey(
          dataRepresentation: Data(contentsOf: file))
        step = "reload sign"
        let ms = try signAndVerify(key)
        report(
          "\(tag) reloaded key works in \(ms) ms: "
            + "fingerprint=\(fingerprint(key.publicKey.x963Representation)) file=\(file.path)")
      } catch {
        report("\(tag) \(step) FAILED: file=\(file.path) \(describe(error))")
      }
    } else if let created {
      do {
        try created.dataRepresentation.write(to: file, options: .atomic)
        report("\(tag) persisted: file=\(file.path)")
      } catch {
        report("\(tag) persist FAILED: file=\(file.path) \(describe(error))")
      }
    }
  }

  /// Returns the signing time in milliseconds.
  private static func signAndVerify(_ key: SecureEnclave.P256.Signing.PrivateKey) throws -> String {
    let start = DispatchTime.now()
    let signature = try key.signature(for: message)
    let nanos = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds

    guard key.publicKey.isValidSignature(signature, for: message) else {
      throw failure("signature did not verify")
    }

    return String(format: "%.2f", Double(nanos) / 1_000_000)
  }

  /// A permanent key is looked up first, so that later runs test the one an earlier run stored.
  private static func secKey(_ name: String, permanent: Bool, dataProtection: Bool) {
    let tag = "seckey[\(name)]"
    let applicationTag = Data("dev.firezone.se-probe.\(name)".utf8)
    var step = "create"

    do {
      let existing = permanent ? lookup(tag, applicationTag, dataProtection: dataProtection) : nil
      let key: SecKey

      if let existing {
        key = existing
      } else {
        let access = try accessControl(kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        var privateKeyAttributes: [String: Any] = [
          kSecAttrIsPermanent as String: permanent,
          kSecAttrAccessControl as String: access,
        ]
        if permanent {
          privateKeyAttributes[kSecAttrApplicationTag as String] = applicationTag
        }
        var attributes: [String: Any] = [
          kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
          kSecAttrKeySizeInBits as String: 256,
          kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
          kSecPrivateKeyAttrs as String: privateKeyAttributes,
        ]
        if dataProtection {
          attributes[kSecUseDataProtectionKeychain as String] = true
        }

        var createError: Unmanaged<CFError>?
        guard let newKey = SecKeyCreateRandomKey(attributes as CFDictionary, &createError) else {
          throw unwrap(createError)
        }
        key = newKey
        report("\(tag) create OK")
      }

      step = "sign"
      var signError: Unmanaged<CFError>?
      guard
        let signature = SecKeyCreateSignature(
          key, .ecdsaSignatureMessageX962SHA256, message as CFData, &signError)
      else {
        throw unwrap(signError)
      }

      step = "verify"
      guard let publicKey = SecKeyCopyPublicKey(key) else {
        throw failure("no public key")
      }
      var verifyError: Unmanaged<CFError>?
      guard
        SecKeyVerifySignature(
          publicKey, .ecdsaSignatureMessageX962SHA256, message as CFData, signature, &verifyError)
      else {
        throw unwrap(verifyError)
      }

      let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? ?? Data()
      report(
        "\(tag) \(existing == nil ? "new" : "reloaded") key works: "
          + "fingerprint=\(fingerprint(publicKeyData))")
    } catch {
      report("\(tag) \(step) FAILED: \(describe(error))")
    }
  }

  private static func lookup(_ tag: String, _ applicationTag: Data, dataProtection: Bool) -> SecKey?
  {
    var query: [String: Any] = [
      kSecClass as String: kSecClassKey,
      kSecAttrApplicationTag as String: applicationTag,
      kSecReturnRef as String: true,
    ]
    if dataProtection {
      query[kSecUseDataProtectionKeychain as String] = true
    }

    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    let statusMessage = SecCopyErrorMessageString(status, nil) as String? ?? "unknown"
    report("\(tag) lookup: status=\(status) (\(statusMessage))")

    guard status == errSecSuccess, let item else { return nil }

    // swiftlint:disable:next force_cast
    return (item as! SecKey)
  }

  private static func accessControl(_ protection: CFString) throws -> SecAccessControl {
    var error: Unmanaged<CFError>?
    guard
      let access = SecAccessControlCreateWithFlags(
        kCFAllocatorDefault, protection, .privateKeyUsage, &error)
    else {
      throw unwrap(error)
    }

    return access
  }

  private static func unwrap(_ error: Unmanaged<CFError>?) -> Error {
    error.map { $0.takeRetainedValue() as Error } ?? failure("no error returned")
  }

  private static func failure(_ description: String) -> Error {
    NSError(domain: "SE-PROBE", code: 0, userInfo: [NSLocalizedDescriptionKey: description])
  }

  private static func fingerprint(_ publicKey: Data) -> String {
    SHA256.hash(data: publicKey).prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  private static func describe(_ error: Error) -> String {
    let nsError = error as NSError

    return "domain=\(nsError.domain) code=\(nsError.code) "
      + "description=\(nsError.localizedDescription) raw=\(String(reflecting: error))"
  }

  private static func report(_ message: String) {
    Log.info("SE-PROBE \(message)")
  }
}
