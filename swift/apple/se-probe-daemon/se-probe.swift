// Secure Enclave probe: can a root process (daemon, system extension) create,
// use and reload a Secure Enclave key, including before any user logs in?
//
// Usage: se-probe <label> <dir>
// Appends results to <dir>/probe.log and keeps the key blob in <dir>/key.blob.

import CryptoKit
import Foundation
import Security
import SystemConfiguration

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write("usage: se-probe <label> <dir>\n".data(using: .utf8)!)
    exit(2)
}
let label = args[1]
let dir = URL(fileURLWithPath: args[2], isDirectory: true)
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let logURL = dir.appendingPathComponent("probe.log")
let blobURL = dir.appendingPathComponent("key.blob")
let message = "firezone secure enclave probe".data(using: .utf8)!
let runID = UUID().uuidString.prefix(8)
let iso = ISO8601DateFormatter()

func log(_ line: String) {
    let text = "\(iso.string(from: Date())) [\(label) \(runID)] \(line)\n"
    print(text, terminator: "")
    if !FileManager.default.fileExists(atPath: logURL.path) {
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
    }
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile()
        h.write(text.data(using: .utf8)!)
        try? h.close()
    }
}

func describe(_ error: Error) -> String {
    let ns = error as NSError
    return "domain=\(ns.domain) code=\(ns.code) desc=\"\(ns.localizedDescription)\" raw=\(String(reflecting: error)) userInfo=\(ns.userInfo)"
}

func describe(_ cf: Unmanaged<CFError>?) -> String {
    guard let e = cf?.takeRetainedValue() else { return "no error object" }
    return describe(e as Error)
}

func fingerprint(_ pub: P256.Signing.PublicKey) -> String {
    SHA256.hash(data: pub.x963Representation).map { String(format: "%02x", $0) }.joined().prefix(16).description
}

func consoleUser() -> String {
    var uid: uid_t = 0
    var gid: gid_t = 0
    guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, &gid) as String? else { return "none" }
    return "\(name)(uid=\(uid))"
}

func bootTime() -> String {
    var tv = timeval()
    var size = MemoryLayout<timeval>.size
    sysctlbyname("kern.boottime", &tv, &size, nil, 0)
    return iso.string(from: Date(timeIntervalSince1970: TimeInterval(tv.tv_sec)))
}

func signAndVerify(_ key: SecureEnclave.P256.Signing.PrivateKey, what: String) {
    do {
        let start = DispatchTime.now()
        let sig = try key.signature(for: message)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        let ok = key.publicKey.isValidSignature(sig, for: message)
        log("\(what): sign OK in \(String(format: "%.2f", ms)) ms, verify=\(ok), fp=\(fingerprint(key.publicKey))")
    } catch {
        log("\(what): sign FAILED \(describe(error))")
    }
}

// Context
log("=== start euid=\(geteuid()) uid=\(getuid()) user=\(NSUserName()) console=\(consoleUser()) uptime=\(Int(ProcessInfo.processInfo.systemUptime))s boot=\(bootTime()) home=\(NSHomeDirectory())")

// a. availability
log("a. SecureEnclave.isAvailable=\(SecureEnclave.isAvailable)")

// e. reload the blob from an earlier run, if any
let hadBlob = FileManager.default.fileExists(atPath: blobURL.path)
if hadBlob {
    do {
        let data = try Data(contentsOf: blobURL)
        let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data)
        log("e. reload OK fp=\(fingerprint(key.publicKey)) console=\(consoleUser()) uptime=\(Int(ProcessInfo.processInfo.systemUptime))s")
        signAndVerify(key, what: "e. reloaded key")
    } catch {
        log("e. reload FAILED console=\(consoleUser()) uptime=\(Int(ProcessInfo.processInfo.systemUptime))s \(describe(error))")
    }
} else {
    log("e. no key.blob yet, skipping reload")
}

// b. create with explicit access control, then with the default
var created: SecureEnclave.P256.Signing.PrivateKey?
var acError: Unmanaged<CFError>?
if let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &acError) {
    do {
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: ac)
        log("b. create (AfterFirstUnlockThisDeviceOnly, .privateKeyUsage) OK fp=\(fingerprint(key.publicKey))")
        created = key
    } catch {
        log("b. create (AfterFirstUnlockThisDeviceOnly, .privateKeyUsage) FAILED \(describe(error))")
    }
} else {
    log("b. SecAccessControlCreateWithFlags FAILED \(describe(acError))")
}
do {
    let key = try SecureEnclave.P256.Signing.PrivateKey()
    log("b. create (default access control) OK fp=\(fingerprint(key.publicKey))")
    if created == nil { created = key }
} catch {
    log("b. create (default access control) FAILED \(describe(error))")
}

// c. sign and verify with the new key
if let key = created {
    signAndVerify(key, what: "c. new key")
}

// d. persist the blob, keeping an existing one so the fingerprint stays comparable across runs
if let key = created {
    if hadBlob {
        log("d. key.blob exists, kept it")
    } else {
        do {
            try key.dataRepresentation.write(to: blobURL, options: .atomic)
            log("d. wrote key.blob (\(key.dataRepresentation.count) bytes) fp=\(fingerprint(key.publicKey))")
        } catch {
            log("d. write key.blob FAILED \(describe(error))")
        }
    }
}

// f. Security framework keys on the Secure Enclave token
func secKeyProbe(permanent: Bool, dataProtection: Bool) {
    let what = "f. SecKeyCreateRandomKey permanent=\(permanent) dataProtectionKeychain=\(dataProtection)"
    let tag = "dev.firezone.se-probe.\(label).\(dataProtection ? "dp" : "file")".data(using: .utf8)!
    var acErr: Unmanaged<CFError>?
    guard let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &acErr) else {
        log("\(what): access control FAILED \(describe(acErr))")
        return
    }

    if permanent {
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecReturnRef as String: true,
        ]
        if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let found = item {
            let key = found as! SecKey
            var err: Unmanaged<CFError>?
            let start = DispatchTime.now()
            if SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, message as CFData, &err) != nil {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
                log("\(what): found existing keychain key, sign OK in \(String(format: "%.2f", ms)) ms")
            } else {
                log("\(what): found existing keychain key, sign FAILED \(describe(err))")
            }
            return
        }
        log("\(what): lookup of existing key status=\(status) \"\(SecCopyErrorMessageString(status, nil) as String? ?? "?")\"")
    }

    var priv: [String: Any] = [
        kSecAttrIsPermanent as String: permanent,
        kSecAttrAccessControl as String: ac,
    ]
    if permanent { priv[kSecAttrApplicationTag as String] = tag }
    var attrs: [String: Any] = [
        kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
        kSecAttrKeySizeInBits as String: 256,
        kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
        kSecPrivateKeyAttrs as String: priv,
    ]
    if dataProtection { attrs[kSecUseDataProtectionKeychain as String] = true }
    var err: Unmanaged<CFError>?
    guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &err) else {
        log("\(what): create FAILED \(describe(err))")
        return
    }
    var signErr: Unmanaged<CFError>?
    let start = DispatchTime.now()
    if SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, message as CFData, &signErr) != nil {
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        log("\(what): create OK, sign OK in \(String(format: "%.2f", ms)) ms")
    } else {
        log("\(what): create OK, sign FAILED \(describe(signErr))")
    }
}

secKeyProbe(permanent: false, dataProtection: false)
secKeyProbe(permanent: true, dataProtection: false)
secKeyProbe(permanent: true, dataProtection: true)
log("=== end")
