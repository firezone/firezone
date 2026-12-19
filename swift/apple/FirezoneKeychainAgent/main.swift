//
//  main.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import AppKit
import FirezoneKit

/// Keeps a connection to the extension, reports whether this login session is the one
/// on the console, and hands the extension the token from this user's keychain.
///
/// The extension can trust that report: it only accepts connections signed as this
/// agent, it takes the user of a connection from the kernel rather than from the
/// agent, and the agent reads the console state of its own session from macOS. So
/// an agent can only speak for the session it runs in. A local administrator can
/// still run anything as any user.
@MainActor
final class KeychainAgent: NSObject, NSApplicationDelegate {
  private static let initialRetryDelay: Duration = .milliseconds(200)

  private let keychainService = UserKeychainService()
  private var connection: NSXPCConnection?
  private var retryDelay = initialRetryDelay
  private var isActive = KeychainAgent.sessionIsOnConsole()

  func applicationDidFinishLaunching(_ notification: Notification) {
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(
      self, selector: #selector(sessionDidBecomeActive),
      name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
    center.addObserver(
      self, selector: #selector(sessionDidResignActive),
      name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
    connect()
  }

  @objc private func sessionDidBecomeActive() {
    isActive = true
    report()
  }

  @objc private func sessionDidResignActive() {
    isActive = false
    report()
  }

  private func connect() {
    let connection = keychainAgentConnection(exporting: keychainService)
    let id = ObjectIdentifier(connection)
    // The extension may not be running yet, or may be replaced or restart. A new
    // connection reports the current state again.
    let closed: @Sendable () -> Void = { [weak self] in
      Task { @MainActor in self?.reconnect(id) }
    }
    connection.interruptionHandler = closed
    connection.invalidationHandler = closed
    connection.resume()
    self.connection = connection
    report()
  }

  private func reconnect(_ id: ObjectIdentifier) {
    guard let connection, ObjectIdentifier(connection) == id else { return }
    self.connection = nil
    connection.invalidate()
    Log.debug("Connection to the tunnel closed, reconnecting in \(retryDelay)")
    let delay = retryDelay
    retryDelay = min(retryDelay * 2, .seconds(1))
    Task {
      try? await Task.sleep(for: delay)
      connect()
    }
  }

  private func report() {
    guard let tunnel = connection?.remoteObjectProxy as? any KeychainAgentXPC else { return }
    let active = isActive
    tunnel.setActive(active) { [weak self] in
      Task { @MainActor in
        self?.retryDelay = KeychainAgent.initialRetryDelay
        Log.info("Reported this login session as \(active ? "active" : "inactive")")
      }
    }
  }

  nonisolated private static func sessionIsOnConsole() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    return session[kCGSessionOnConsoleKey as String] as? Bool ?? false
  }
}

/// Loads and deletes the token in the keychain of the user this agent runs as, for the tunnel.
final class UserKeychainService: NSObject, KeychainAgentTokenXPC {
  func loadToken(reply: @escaping @Sendable (Data?, NSError?) -> Void) {
    do {
      let token = try Token.loadFromUserKeychain()
      Log.info("The tunnel asked for the token, " + (token == nil ? "there is none" : "found it"))
      reply(try token.map { try PropertyListEncoder().encode($0) }, nil)
    } catch {
      Log.error(error)
      reply(nil, Self.replyError(error))
    }
  }

  func deleteToken(reply: @escaping @Sendable (NSError?) -> Void) {
    do {
      try Token.deleteFromUserKeychain()
      Log.info("Deleted the token at the tunnel's request")
      reply(nil)
    } catch {
      Log.error(error)
      reply(Self.replyError(error))
    }
  }

  /// Keeps the keychain status as the code, which a bridged `KeychainError` would lose.
  private static func replyError(_ error: any Error) -> NSError {
    guard case KeychainError.appleSecError(let call, let status) = error else {
      return error as NSError
    }
    return NSError(
      domain: NSOSStatusErrorDomain, code: Int(status),
      userInfo: [NSLocalizedDescriptionKey: "\(call) returned \(status)"])
  }
}

let application = NSApplication.shared
let delegate = KeychainAgent()
application.setActivationPolicy(.prohibited)
application.delegate = delegate
application.run()
