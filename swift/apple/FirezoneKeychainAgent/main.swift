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
  private let client = KeychainAgentClient(isActive: KeychainAgent.sessionIsOnConsole())

  func applicationDidFinishLaunching(_ notification: Notification) {
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(
      self, selector: #selector(sessionDidBecomeActive),
      name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
    center.addObserver(
      self, selector: #selector(sessionDidResignActive),
      name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
    // The extension refuses a process whose bundle was replaced on disk.
    client.onDisconnect = {
      guard BundleHelper.isReplaced() else { return }
      Log.info("Firezone was updated, exiting so that launchd starts the new agent")
      exit(0)
    }
    client.start()
  }

  @objc private func sessionDidBecomeActive() {
    Task { await client.setActive(true) }
  }

  @objc private func sessionDidResignActive() {
    Task { await client.setActive(false) }
  }

  nonisolated private static func sessionIsOnConsole() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    return session[kCGSessionOnConsoleKey as String] as? Bool ?? false
  }
}

let application = NSApplication.shared
let delegate = KeychainAgent()
application.setActivationPolicy(.prohibited)
application.delegate = delegate
application.run()
