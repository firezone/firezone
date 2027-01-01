//
//  AuthClient.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import AuthenticationServices
import CryptoKit
import Foundation

enum AuthClientError: LocalizedError {
  case invalidCallbackURL
  case randomNumberGenerationFailure(errorStatus: Int32)
  case invalidAuthURL

  var errorDescription: String? {
    switch self {
    case .invalidCallbackURL:
      return """
        Invalid callback URL. Please try signing in again.
        If this issue persists, contact your administrator.
        """
    case .randomNumberGenerationFailure(let errorStatus):
      return """
        Could not generate secure sign in params. Please try signing in again.
        If this issue persists, contact your administrator.

        Code: \(errorStatus)
        """
    case .invalidAuthURL:
      return """
        The provided Auth URL seems invalid. Please double-check your settings.
        """
    }
  }
}

struct AuthClient {
  static let httpsCallbackPath = "/sign_in/client_callback"
  private static let httpsCallbackHosts: Set<String> = [
    "app.firezone.dev", "eu.app.firezone.dev", "app.firez.one",
  ]

  static var isHTTPSCallbackSupported: Bool {
    if #available(iOS 17.4, macOS 14.4, *) { return true }
    return false
  }

  /// The host of the claimed https callback, or nil to use the custom URL scheme.
  let httpsCallbackHost: String?

  private var authURL: URL
  private var state: String
  private var nonce: String

  init?(authURL: URL, isHTTPSCallbackSupported: Bool = Self.isHTTPSCallbackSupported) throws {
    self.authURL = authURL
    state = try Self.createRandomHexString(byteCount: 32)
    nonce = try Self.createRandomHexString(byteCount: 32)

    let host = authURL.host?.lowercased()
    if isHTTPSCallbackSupported, authURL.scheme == "https", let host,
      Self.httpsCallbackHosts.contains(host)
    {
      httpsCallbackHost = host
    } else {
      httpsCallbackHost = nil
    }
  }

  // Only the hash leaves the app. The token needs the nonce itself.
  static func sha256Hex(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  // Builds a full URL to send to the portal
  func build() throws -> URL {
    let url =
      authURL
      .appendingQueryItem(URLQueryItem(name: "state", value: state))
      .appendingQueryItem(URLQueryItem(name: "nonce_hash", value: Self.sha256Hex(nonce)))
      .appendingQueryItem(URLQueryItem(name: "as", value: "gui-client"))

    guard httpsCallbackHost != nil else { return url }
    return url.appendingQueryItem(URLQueryItem(name: "callback", value: "https"))
  }

  @MainActor
  func completeSignIn(
    from url: URL?, configuration: Configuration, signInSettings: SignInSettings
  ) throws -> (token: String, signInSettings: SignInSettings) {
    guard let url = url,
      let urlComponents = callbackParams(from: url),
      let returnedState = urlComponents.sanitizedQueryParam("state"),
      areStringsEqualConstantTime(state, returnedState),
      let fragment = urlComponents.sanitizedQueryParam("fragment")
    else {
      throw AuthClientError.invalidCallbackURL
    }

    let controlPlane: ControlPlane?
    switch urlComponents.sanitizedQueryParam("region") {
    case "us": controlPlane = .cloudUs
    case "eu": controlPlane = .cloudEu
    default: controlPlane = nil
    }
    guard let urls = controlPlane?.urls else { return (nonce + fragment, signInSettings) }

    if !configuration.isAuthURLForced { configuration.authURL = urls.authURL }
    if !configuration.isApiURLForced { configuration.apiURL = urls.apiURL }

    return (
      nonce + fragment,
      SignInSettings(
        accountSlug: signInSettings.accountSlug,
        authURL: configuration.authURL,
        apiURL: configuration.apiURL
      )
    )
  }

  private func callbackParams(from url: URL) -> URLComponents? {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return nil
    }
    guard let httpsCallbackHost else { return components }

    guard components.scheme == "https",
      components.host?.lowercased() == httpsCallbackHost,
      components.path == Self.httpsCallbackPath,
      let fragment = components.percentEncodedFragment
    else {
      return nil
    }

    return URLComponents(string: "?" + fragment)
  }

  private static func createRandomHexString(byteCount: Int) throws -> String {
    var bytes = [Int8](repeating: 0, count: byteCount)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)

    guard status == errSecSuccess else {
      throw AuthClientError.randomNumberGenerationFailure(errorStatus: status)
    }

    return bytes.map { String(format: "%02hhx", $0) }.joined()
  }

  private func areStringsEqualConstantTime(_ string1: String, _ string2: String) -> Bool {
    let charArray1 = string1.utf8CString
    let charArray2 = string2.utf8CString

    if charArray1.count != charArray2.count {
      return false
    }

    var result: CChar = 0
    for (char1, char2) in zip(charArray1, charArray2) {
      // Iff all the XORs result in 0, then the strings are equal
      result |= (char1 ^ char2)
    }

    return result == 0
  }
}

extension URL {
  func appendingQueryItem(_ queryItem: URLQueryItem) -> URL {
    guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else {
      return self
    }

    components.queryItems = (components.queryItems ?? []) + [queryItem]
    return components.url ?? self
  }
}

extension URLComponents {
  func sanitizedQueryParam(_ queryParam: String) -> String? {
    let value = self.queryItems?.first(where: { $0.name == queryParam })?.value

    return value?.removingPercentEncoding?.replacingOccurrences(of: "+", with: " ")
  }
}
