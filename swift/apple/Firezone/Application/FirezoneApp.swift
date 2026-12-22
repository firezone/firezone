//
//  FirezoneApp.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Combine
import FirezoneKit
import Sentry
import SwiftUI

struct FirezoneApp: App {
  #if os(macOS)
    /// Frames in the menu bar connecting / disconnecting animations, which run
    /// from an empty "F" to a full one and back.
    private static let animationFrameCount = 4

    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var connectingAnimationFrame: Int = 0
  #endif

  @StateObject var store: Store
  @StateObject private var errorHandler = GlobalErrorHandler()

  init() {
    #if os(iOS)
      // Initialize Telemetry as early as possible
      Telemetry.start()
    #endif

    installCertificateParser()

    #if DEBUG
      // `--mock-tunnel` runs the real Store against a canned backend (see MockTunnel.swift).
      let store = Store.mockFromCommandLine() ?? Store()

      #if os(iOS)
        // Before the scenes exist, so the bars are built from the appearance it
        // sets rather than adopting it on their next update.
        UIApplication.applyMockPresentation()
      #else
        NSApplication.applyMockPresentation()
      #endif
    #else
      let store = Store()
    #endif

    #if os(iOS)
      Task { await store.start() }
    #else
      store.isMenuBarIconShown = !LaunchAgentManager.isEnabled
    #endif

    _store = StateObject(wrappedValue: store)

    #if os(macOS)
      appDelegate.store = store
    #endif
  }

  var body: some Scene {
    #if os(iOS)
      WindowGroup {
        AppView()
          .environmentObject(errorHandler)
          .environmentObject(store)
          // The status bar's clock and date would re-render every screenshot.
          .statusBarHidden(MockRun.isActive)
      }
    #elseif os(macOS)
      mainWindowScene(store: store)
        .handlesExternalEvents(
          matching: [AppView.WindowDefinition.main.externalEventMatchString]
        )
      settingsScene(store: store)

      MenuBarExtra(isInserted: $store.isMenuBarIconShown) {
        MenuBarView()
          .environmentObject(store)
          .onReceive(connectingAnimationPublisher) { _ in
            connectingAnimationFrame = (connectingAnimationFrame + 1) % Self.animationFrameCount
          }
          .onReceive(store.$menuBarOpenRequested) { requested in
            if requested {
              StatusItemIntrospection.statusItem()?.button?.performClick(nil)
              store.menuBarOpenRequested = false
            }
          }
      } label: {
        Label {
          Text("Firezone")
        } icon: {
          Image(menuBarIconName)
            .renderingMode(.template)
        }
      }
      .menuBarExtraStyle(.menu)
      .commands {
        CommandGroup(replacing: .appTermination) {
          Button(store.quitMenuTitle) {
            store.quitApp()
          }
          .keyboardShortcut("q")
        }
      }
    #endif
  }

  #if os(macOS)
    var menuBarIconName: String {
      switch store.vpnStatus {
      case .connecting, .reasserting:
        return "MenuBarIconConnecting\(connectingAnimationFrame + 1)"
      case .disconnecting:
        return "MenuBarIconDisconnecting\(connectingAnimationFrame + 1)"
      default:
        return store.menuBarIconName
      }
    }

    /// Publisher that emits timer ticks only when VPN is in a transitional state
    private var connectingAnimationPublisher: AnyPublisher<Date, Never> {
      Timer.publish(every: 0.125, on: .main, in: .common)
        .autoconnect()
        .filter { [store] _ in
          switch store.vpnStatus {
          case .connecting, .disconnecting, .reasserting:
            return true
          default:
            return false
          }
        }
        .eraseToAnyPublisher()
    }
  #endif
}

/// Hands FirezoneKit the certificate parser the settings screen calls back into.
///
/// Parsing lives in Rust. FirezoneKit is a Swift package and cannot import the
/// UniFFI bindings, so every entry point has to install this before a screen
/// asks for a certificate's details; without it they all report the same parse
/// failure instead of the certificate they were given.
@MainActor
func installCertificateParser() {
  X509CertificateParser.use { der in
    guard let parsed = parseClientCertificate(der: der) else { return nil }

    return DeviceTrustCertificateSummary(
      fields: parsed.detailFields.map { field in
        DeviceTrustCertificateField(
          label: field.label,
          value: field.value,
          problem: field.problem.map { DeviceTrustValidationError($0) }
        )
      }
    )
  }
}

extension DeviceTrustValidationError {
  init(_ error: ValidationError) {
    switch error {
    case .empty: self = .empty
    case .tooLong: self = .tooLong
    case .ambiguous: self = .ambiguous
    case .placeholderIdentifier: self = .placeholderIdentifier
    case .unknownAttribute: self = .unknownAttribute
    case .notYetValid: self = .notYetValid
    case .expired: self = .expired
    case .missingClientAuthEku: self = .missingClientAuthEku
    case .digitalSignatureNotAllowed: self = .digitalSignatureNotAllowed
    }
  }
}

#if os(macOS)
  @MainActor
  final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let softwareUpdateURL = URL(
      string: "x-apple.systempreferences:com.apple.preferences.softwareupdate"
    )!

    var store: Store?

    private let launchedAt = ContinuousClock.now
    private let keychainAgent = KeychainAgentClient(isActive: AppDelegate.sessionIsOnConsole())
    private var arbiter: CopyArbiter?
    private var isRunning = false
    /// Whether another copy was there at launch or since. Usually the user opened it, and
    /// expects to see this one take its place.
    private var sawOtherCopy = false
    private var olderCopyAlert: NSAlert?
    private var cancellables: Set<AnyCancellable> = []

    func applicationWillFinishLaunching(_ notification: Notification) {
      // The copy the user opened may exit before this one has finished launching.
      sawOtherCopy = !LaunchAgentManager.otherCopies().isEmpty
    }

    func applicationDidFinishLaunching(_: Notification) {
      // SwiftUI will show the first window group, so close it on launch
      _ = AppView.WindowDefinition.allCases.map { $0.window()?.close() }

      if LaunchAgentManager.isEnabled {
        Task { await arbitrateCopies() }
      } else {
        run()
      }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
      false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
      guard isRunning else {
        sawOtherCopy = true
        if LaunchAgentManager.hasCopyFromBeforeInstall() { askToQuitOlderCopy() }
        return false
      }
      guard let store, !store.isMenuBarIconShown else { return true }

      store.reopen()
      return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
      // Stopping is a request rather than an operation to wait on, so there is
      // nothing left for the app to defer its termination for once it is made.
      store?.requestStop()

      return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
      Log.log("\(#function) - app is about to quit")
    }

    /// Settles which copy of the app runs, and keeps checking for as long as this one does.
    private func arbitrateCopies() async {
      let isLaunchdCopy = LaunchAgentManager.isLaunchdCopy
      var expectsLaunchdCopy = false
      if isLaunchdCopy {
        startKeychainAgent()
      } else {
        // Nobody else running means launchd isn't running this version of the app.
        expectsLaunchdCopy = await LaunchAgentManager.register(restart: !sawOtherCopy)
      }

      arbiter = CopyArbiter(
        isLaunchdCopy: isLaunchdCopy, pid: getpid(), expectsLaunchdCopy: expectsLaunchdCopy,
        now: .now)
      NSWorkspace.shared.publisher(for: \.runningApplications)
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.checkCopies() }
        .store(in: &cancellables)

      while true {
        let isSettled = checkCopies() == .run
        try? await Task.sleep(for: isSettled ? .seconds(5) : .milliseconds(500))
      }
    }

    @discardableResult
    private func checkCopies() -> CopyArbiter.Decision? {
      let others = LaunchAgentManager.otherCopies()
      if !others.isEmpty { sawOtherCopy = true }

      guard
        let decision = arbiter?.decide(
          others: others, hasOlder: LaunchAgentManager.hasCopyFromBeforeInstall(),
          isOutdated: LaunchAgentManager.isOutdated(), now: .now)
      else { return nil }

      switch decision {
      case .run where !isRunning:
        Log.info("Running, \(launchedAt.duration(to: .now)) after launch")
        if !LaunchAgentManager.isLaunchdCopy {
          store?.showMenuBarIcon(because: "launchd runs no other copy")
        } else if sawOtherCopy {
          store?.showMenuBarIcon(because: "Firezone was opened")
        }
        run()
      case .yield:
        exitKeepingTunnel("Leaving it to the copies with pid \(others)")
      case .replace:
        exitKeepingTunnel("The app on disk has another version")
      case .askToQuitOlder:
        askToQuitOlderCopy()
      case .run, .wait:
        break
      }
      return decision
    }

    private func askToQuitOlderCopy() {
      guard olderCopyAlert == nil else { return }

      Log.info("Asking the user to quit an older version of Firezone")
      let alert = NSAlert()
      alert.messageText = "An older version of Firezone is still running"
      alert.informativeText = "Quit it from the menu bar to start the new version."
      alert.alertStyle = .warning
      alert.addButton(withTitle: "OK")
      olderCopyAlert = alert

      Task {
        _ = await MacOSAlert.show(alert)
        olderCopyAlert = nil
        if !LaunchAgentManager.isLaunchdCopy, LaunchAgentManager.hasCopyFromBeforeInstall() {
          exitKeepingTunnel("An older version is still running")
        }
      }
    }

    private func run() {
      guard let store else { return }

      isRunning = true
      if let window = olderCopyAlert?.window { window.sheetParent?.endSheet(window) }
      Telemetry.start()
      AppView.subscribeToGlobalEvents(store: store)
      Task { await store.start() }

      if LaunchAgentManager.isLaunchdCopy {
        Task { await LaunchAgentManager.removeLoginItem() }
      } else if !MockRun.isActive {
        startKeychainAgent()
      }

      if store.isMenuBarIconShown {
        // Show alert for macOS 15.0.x which has issues with Network Extensions.
        maybeShowOutdatedAlert()
      }
    }

    /// Exits without `applicationShouldTerminate`, which stops the tunnel.
    private func exitKeepingTunnel(_ reason: String) -> Never {
      Log.info("Exiting \(launchedAt.duration(to: .now)) after launch: \(reason)")
      Log.flush()
      exit(0)
    }

    private func startKeychainAgent() {
      let center = NSWorkspace.shared.notificationCenter
      center.addObserver(
        self, selector: #selector(sessionDidBecomeActive),
        name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
      center.addObserver(
        self, selector: #selector(sessionDidResignActive),
        name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
      // The extension refuses a process whose bundle was replaced on disk.
      keychainAgent.onDisconnect = { [weak self] in self?.checkCopies() }
      keychainAgent.start()
    }

    @objc private func sessionDidBecomeActive() {
      Task { await keychainAgent.setActive(true) }
    }

    @objc private func sessionDidResignActive() {
      Task { await keychainAgent.setActive(false) }
    }

    nonisolated private static func sessionIsOnConsole() -> Bool {
      guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
      return session[kCGSessionOnConsoleKey as String] as? Bool ?? false
    }

    private func maybeShowOutdatedAlert() {
      let osVersion = ProcessInfo.processInfo.operatingSystemVersion

      guard osVersion.majorVersion == 15,
        osVersion.minorVersion == 0
      else {
        return
      }

      Task { @MainActor in
        let alert = NSAlert()
        alert.messageText = "macOS Update Required"
        alert.informativeText =
          """
          macOS 15.0 contains a known issue that can prevent Firezone and other VPN
          apps from functioning correctly. It's highly recommended you upgrade to
          macOS 15.1 or higher.
          """
        alert.addButton(withTitle: "Open System Preferences")
        alert.addButton(withTitle: "OK")

        let response = await MacOSAlert.show(alert)

        if response == .alertFirstButtonReturn {
          await NSWorkspace.shared.openAsync(Self.softwareUpdateURL)
        }
      }
    }
  }
#endif

#if os(macOS)
  @MainActor
  func mainWindowScene(store: Store) -> some Scene {
    WindowGroup(
      "Welcome to Firezone",
      id: AppView.WindowDefinition.main.identifier
    ) {
      AppView()
        .environmentObject(store)
    }
  }

  @MainActor
  func settingsScene(store: Store) -> some Scene {
    Settings {
      SettingsView(store: store)
    }
  }
#endif

#if os(macOS) && DEBUG
  // The apps a `--mock-window` run launches, one per window it can name.
  struct UITestMainApp: App {
    @StateObject var store = uiTestStore()

    var body: some Scene {
      mainWindowScene(store: store)
      windowOpenerExtra(id: AppView.WindowDefinition.main.identifier)
    }
  }

  struct UITestSettingsApp: App {
    @StateObject var store = uiTestStore()

    var body: some Scene {
      settingsScene(store: store)
      MenuBarExtra {
        EmptyView()
      } label: {
        SettingsOpener { openSettings in
          Text("Firezone UI Test")
            .onAppear { openSettings() }
        }
      }
    }
  }

  struct UITestAboutApp: App {
    init() {
      NSApplication.applyMockPresentation()
    }

    var body: some Scene {
      MenuBarExtra {
        EmptyView()
      } label: {
        Text("Firezone UI Test")
          .onAppear { NSApp.showAboutPanel() }
      }
    }
  }

  /// A menu bar scene whose one job is presenting the window scene beside it.
  ///
  /// XCUITest's launch presents no scene at all, and `openWindow` lives in a
  /// view's environment, so opening a window takes a view that exists without
  /// one: a menu bar item's label is built for the status bar at launch.
  @MainActor
  func windowOpenerExtra(id windowID: String) -> some Scene {
    MenuBarExtra {
      EmptyView()
    } label: {
      WindowOpenerLabel(windowID: windowID)
    }
  }

  private struct WindowOpenerLabel: View {
    @Environment(\.openWindow) private var openWindow

    let windowID: String

    var body: some View {
      Text("Firezone UI Test")
        .onAppear { openWindow(id: windowID) }
    }
  }

  @MainActor
  private func uiTestStore() -> Store {
    NSApplication.applyMockPresentation()
    installCertificateParser()

    let store = Store.mockFromCommandLine() ?? Store()
    Task { await store.start() }

    return store
  }
#endif
