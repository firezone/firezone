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

  private let token = UserToken()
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
    let connection = keychainAgentConnection(exporting: token)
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
    retryDelay = min(retryDelay * 2, .seconds(10))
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

/// The token in the keychain of the user this agent runs as.
final class UserToken: NSObject, KeychainAgentTokenXPC {
  func token(reply: @escaping @Sendable (Data?) -> Void) {
    do {
      let token = try Token.loadForUser()
      Log.info("The tunnel asked for the token, " + (token == nil ? "there is none" : "found it"))
      reply(try token.map { try PropertyListEncoder().encode($0) })
    } catch {
      Log.error(error)
      reply(nil)
    }
  }

  func saveToken(_ token: Data, reply: @escaping @Sendable (Bool) -> Void) {
    do {
      try Token.saveForUser(PropertyListDecoder().decode(Token.self, from: token))
      Log.info("Saved the token the tunnel handed over")
      reply(true)
    } catch {
      Log.error(error)
      reply(false)
    }
  }

  func deleteToken(reply: @escaping @Sendable (Bool) -> Void) {
    do {
      try Token.deleteForUser()
      Log.info("Deleted the token at the tunnel's request")
      reply(true)
    } catch {
      Log.error(error)
      reply(false)
    }
  }
}

let application = NSApplication.shared
let delegate = KeychainAgent()
application.setActivationPolicy(.prohibited)
application.delegate = delegate
application.run()
