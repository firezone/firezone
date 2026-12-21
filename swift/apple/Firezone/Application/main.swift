//
//  main.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation

#if os(macOS)
  import ArgumentParser
  import FirezoneKit
  import SystemConfiguration

  /// Runs an async command the way `@main` would. Binding the concrete type here is what
  /// picks the asynchronous `main()`; calling it on the protocol resolves to the
  /// synchronous one inherited from `ParsableCommand`.
  ///
  /// Returns `Never` deliberately: `main()` only exits on the way out of an error, and
  /// returning normally would carry on into the app and open its window.
  func runHeadlessClient<Command: AsyncParsableCommand>(_ command: Command.Type) async -> Never {
    await command.main()
    command.exit()
  }

  /// Keeps a connection to the extension, reports whether this login session is the one
  /// on the console, and hands the extension the token from this user's keychain.
  ///
  /// The extension can trust that report: it only accepts connections signed as the app,
  /// it takes the user of a connection from the kernel rather than from the agent, and
  /// the agent compares the console user from macOS with its own. So an agent can
  /// only speak for the session it runs in. A local administrator can still run anything
  /// as any user.
  enum KeychainAgent {
    /// Reports each change of the console to the extension, for as long as it runs.
    @MainActor
    static func run() async {
      let changes = consoleChanges()
      var isActive = sessionIsOnConsole(nil)
      let client = KeychainAgentClient(isActive: isActive)
      client.start()
      for await active in changes where active != isActive {
        isActive = active
        await client.setActive(active)
      }
    }

    /// Whether this session is on the console, each time the console user changes.
    ///
    /// Watches the console user rather than AppKit's session notifications: a process
    /// that uses AppKit registers with LaunchServices as a running Firezone app.
    private static func consoleChanges() -> AsyncStream<Bool> {
      AsyncStream { continuation in
        let observer = ConsoleObserver(continuation)
        var context = SCDynamicStoreContext(
          version: 0, info: Unmanaged.passUnretained(observer).toOpaque(), retain: nil,
          release: nil, copyDescription: nil)
        guard
          let store = SCDynamicStoreCreate(
            nil, "dev.firezone.firezone.keychain-agent" as CFString,
            { store, _, info in
              guard let info else { return }
              let observer = Unmanaged<ConsoleObserver>.fromOpaque(info).takeUnretainedValue()
              observer.continuation.yield(KeychainAgent.sessionIsOnConsole(store))
            }, &context)
        else {
          continuation.finish()
          return
        }
        let keys = [SCDynamicStoreKeyCreateConsoleUser(nil)] as CFArray
        SCDynamicStoreSetNotificationKeys(store, keys, nil)
        SCDynamicStoreSetDispatchQueue(store, .main)
        observer.store = store
        // Keeps the observer, which the store's callback uses, alive until the stream ends.
        continuation.onTermination = { _ in observer.stop() }
      }
    }

    private static func sessionIsOnConsole(_ store: SCDynamicStore?) -> Bool {
      var uid: uid_t = 0
      guard SCDynamicStoreCopyConsoleUser(store, &uid, nil) != nil else { return false }
      return uid == getuid()
    }

    private final class ConsoleObserver: @unchecked Sendable {
      let continuation: AsyncStream<Bool>.Continuation
      var store: SCDynamicStore?

      init(_ continuation: AsyncStream<Bool>.Continuation) {
        self.continuation = continuation
      }

      func stop() {
        guard let store else { return }
        SCDynamicStoreSetDispatchQueue(store, nil)
        self.store = nil
      }
    }
  }

  // The headless client is this same binary, reached through the symlink beside it at
  // Contents/MacOS/firezone-cli, which the wrapper script Contents/Resources/bin/firezone
  // starts at its real path. Run that way it keeps the app's bundle identity, and so can
  // see the VPN configuration and system extension that belong to the app. A separate
  // bundle could not: NETunnelProviderManager only hands an app the configurations that
  // app itself created. The comparison is case-sensitive on purpose: the app's own executable is
  // `Firezone`.
  let invokedAs = URL(fileURLWithPath: CommandLine.arguments.first ?? "").lastPathComponent
  if invokedAs == "firezone" || invokedAs == "firezone-cli" {
    // Reached through a symlink anywhere but Contents/MacOS, macOS gives us no bundle
    // at all, and with it no identity, no VPN configuration and no system extension.
    // Say so, rather than failing later on something that reads as unrelated.
    guard Bundle.main.bundleIdentifier != nil else {
      FileHandle.standardError.write(
        Data(
          """
          Run firezone through the wrapper script inside Firezone.app, for example
          /Applications/Firezone.app/Contents/Resources/bin/firezone.

          A symlink to the binary does not work, because it leaves the client without
          the app's identity. To have firezone on your PATH, add that directory instead:

            echo /Applications/Firezone.app/Contents/Resources/bin | sudo tee /etc/paths.d/firezone

          """.utf8))
      exit(1)
    }

    if invokedAs == "firezone-cli" {
      FileHandle.standardError.write(
        Data(
          """
          warning: firezone-cli is deprecated and will be removed in a future release; use firezone instead

          """.utf8))
    }

    await runHeadlessClient(FirezoneCLI.self)
  }

  // The keychain agent is this same binary too, started by launchd through the symlink
  // Contents/MacOS/firezone-keychain-agent. Running with the app's identity gives it
  // the app's keychain access group, which holds the token.
  if invokedAs == "firezone-keychain-agent" {
    Log.useKeychainAgentOutput()
    await KeychainAgent.run()
    // Not reached while the agent works; launchd restarts it if it stops.
    exit(1)
  }
#endif

#if os(macOS) && DEBUG
  // A screenshot run wants exactly one window on the screen, and which one is
  // an argument. Each choice is its own app (see FirezoneApp.swift), picked
  // here because an app's scene list is fixed once its `main` runs.
  switch FirezoneKit.MockWindow.fromCommandLine() {
  case .main:
    UITestMainApp.main()
  case .settings:
    UITestSettingsApp.main()
  case .about:
    UITestAboutApp.main()
  case nil:
    break
  }
#endif

FirezoneApp.main()
