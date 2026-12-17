//
//  TunnelCredential.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation

/// What the app hands the tunnel to sign in with, in its start options or in a message.
public struct TunnelCredential: Codable, Sendable {
  public let token: String
  public let signInSettings: SignInSettings?

  public init(token: String, signInSettings: SignInSettings?) {
    self.token = token
    self.signInSettings = signInSettings
  }

  public init(_ token: Token) {
    self.init(token: token.description, signInSettings: token.signInSettings)
  }

  /// Reads the credential from a tunnel's start options, `nil` when they carry none.
  // swiftlint:disable:next discouraged_optional_collection - Apple API signature
  public init?(startOptions options: [String: NSObject]?) throws {
    guard let token = options?["token"] as? String else { return nil }

    let signInSettings = try (options?["signInSettings"] as? Data).map {
      try PropertyListDecoder().decode(SignInSettings.self, from: $0)
    }

    self.init(token: token, signInSettings: signInSettings)
  }

  func startOptions() throws -> [String: NSObject] {
    var options: [String: NSObject] = ["token": token as NSObject]

    if let signInSettings {
      options["signInSettings"] = try PropertyListEncoder().encode(signInSettings) as NSObject
    }

    return options
  }
}
