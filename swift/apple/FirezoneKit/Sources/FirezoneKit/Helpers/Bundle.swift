//
//  Bundle.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation

public enum BundleHelper {
  static func isAppStore() -> Bool {
    if let receiptURL = Bundle.main.appStoreReceiptURL,
      FileManager.default.fileExists(atPath: receiptURL.path)
    {
      return true
    }

    return false
  }

  /// Whether telemetry was switched off when this bundle was built. Apple builds
  /// default to no telemetry; official release scripts explicitly opt in.
  static var noTelemetry: Bool {
    Bundle.main.object(forInfoDictionaryKey: "NoTelemetry") as? String == "true"
  }

  static var gitSha: String? {
    if MockRun.isActive { return "00000000" }

    guard let gitSha = Bundle.main.object(forInfoDictionaryKey: "GitSha") as? String,
      !gitSha.isEmpty
    else { return nil }

    return gitSha
  }

  static var shortGitSha: String? {
    gitSha.map { String($0.prefix(8)) }
  }

  static var commitURL: URL? {
    gitSha.flatMap { URL(string: "https://github.com/firezone/firezone/commit/\($0)") }
  }

  /// Whether an update replaced this process's bundle on disk with another build.
  ///
  /// An installer may be writing the file, so one that can't be read is no update.
  public static func isReplaced() -> Bool {
    let infoPlist = Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")
    guard let data = try? Data(contentsOf: infoPlist),
      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
      let installed = (plist as? [String: Any])?["CFBundleVersion"] as? String
    else { return false }

    return installed != Bundle.main.infoDictionary?["CFBundleVersion"] as? String
  }

  public static var buildNumber: String {
    Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
  }

  public static var version: String {
    if MockRun.isActive { return "1.0.0" }

    return Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
  }

  /// The marketing version and the commit it was built from, as "1.5.24 (0123abcd)".
  static var versionDescription: String {
    return "\(version) (\(shortGitSha ?? "unknown"))"
  }

  /// The app group the app shares with its extensions, or `nil` when the bundle's
  /// Info.plist declares no `AppGroupIdentifier`, which is every process except the app
  /// and its extensions (a test, most obviously).
  static var appGroupIdIfPresent: String? {
    Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String
  }

  public static var appGroupId: String {
    guard let appGroupId = appGroupIdIfPresent else {
      fatalError("AppGroupIdentifier missing in app's Info.plist")
    }
    return appGroupId
  }
}
