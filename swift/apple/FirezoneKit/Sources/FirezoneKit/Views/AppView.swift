//
//  AppView.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Combine
import NetworkExtension
import SwiftUI
import UserNotifications

/// This is the primary view manager for the app. It differs quite a bit between and macOS and
/// iOS so an effort was made to keep the platform-dependent logic as contained as possible.
///
/// The main differences are:
/// - macOS has a menubar which is not a SwiftUI view
/// - iOS has a regular SwiftUI view to show the same
/// - macOS only shows the WelcomeView on first launch (like Windows/Linux)
/// - iOS shows the WelcomeView as it main view for launching auth

public struct AppView: View {
  @EnvironmentObject var store: Store

  #if os(macOS)
    // This is a static function because the Environment Object is not present at initialization time when we want to
    // subscribe the AppView to certain Store properties to control the main window lifecycle which SwiftUI doesn't
    // handle.
    private static var cancellables: Set<AnyCancellable> = []
    public static func subscribeToGlobalEvents(store: Store) {
      store.$vpnStatus
        .combineLatest(store.$systemExtensionStatus)
        .receive(on: DispatchQueue.main)
        // Prevents flurry of windows from opening
        .debounce(for: .seconds(0.3), scheduler: DispatchQueue.main)
        // The store also publishes a status that stays the same
        .removeDuplicates { $0 == $1 }
        .sink(receiveValue: { vpnStatus, systemExtensionStatus in
          // Open window in case permissions are revoked. An extension that is still being
          // checked or replaced needs nothing from the user.
          if vpnStatus == .invalid || systemExtensionStatus == .needsInstall {
            isSetupIncomplete = true
            WindowDefinition.main.openWindow()
            return
          }

          guard vpnStatus != nil, systemExtensionStatus?.isUsable == true else { return }

          let isFirstLaunch = !launchedBefore(userDefaults: store.userDefaults)
          if isSetupIncomplete || isFirstLaunch {
            // Shows where to sign in. On the first launch, an MDM profile may have done the setup.
            isSetupIncomplete = false
            WindowDefinition.main.openWindow()
          } else {
            // Close window for day to day use
            WindowDefinition.main.window()?.close()
          }
        })
        .store(in: &cancellables)
    }

    public enum WindowDefinition: String, CaseIterable {
      case main

      public var identifier: String { "firezone-\(rawValue)" }
      public var externalEventMatchString: String { rawValue }
      // Simple custom scheme URL with known rawValue is guaranteed valid
      // swiftlint:disable:next force_unwrapping
      public var externalEventOpenURL: URL { URL(string: "firezone://\(rawValue)")! }

      @MainActor public func openWindow() {
        if let window = NSApp.windows.first(where: {
          $0.identifier?.rawValue.hasPrefix(identifier) ?? false
        }) {
          // Order existing window front
          NSApp.activate(ignoringOtherApps: true)
          window.makeKeyAndOrderFront(self)
        } else {
          // Open new window
          Task { await NSWorkspace.shared.openAsync(externalEventOpenURL) }
        }
      }

      @MainActor public func window() -> NSWindow? {
        NSApp.windows.first { window in
          if let windowId = window.identifier?.rawValue {
            return windowId.hasPrefix(self.identifier)
          }
          return false
        }
      }
    }

    private static func launchedBefore(userDefaults: UserDefaults) -> Bool {
      let bool = userDefaults.bool(forKey: "launchedBefore")
      userDefaults.set(true, forKey: "launchedBefore")

      return bool
    }

    // Whether something was missing when the statuses last changed.
    private static var isSetupIncomplete = false

    // Outlasts `needsSetup` for a moment, so that the last step is seen to be done.
    @State private var showsSetup = false

    private var needsSetup: Bool {
      store.systemExtensionStatus == .needsInstall
        || (store.vpnStatus == .invalid && store.vpnConfigurationManager == nil)
    }
  #endif

  public init() {}

  @ViewBuilder
  public var body: some View {
    #if os(iOS)
      switch (store.vpnStatus, store.decision) {
      case (nil, _), (_, nil):
        ProgressView()
      case (.invalid, _) where store.vpnConfigurationManager == nil:
        GrantVPNView()
      case (_, .notDetermined):
        GrantNotificationsView()
      case (.disconnected, _), (.invalid, _):
        // A freshly installed configuration reports `.invalid` until the system
        // finishes registering it. The `.invalid` + no-manager case is handled
        // above, so reaching here means the configuration is installed and the
        // user just needs to sign in (which enables it and settles the status).
        IOSNavigationView {
          WelcomeView()
        }
      case (_, _):
        IOSNavigationView {
          SessionView()
        }
      }
    #elseif os(macOS)
      ZStack {
        if store.systemExtensionStatus == nil && store.vpnStatus == nil {
          VStack {
            ProgressView()
            Text("Getting things ready... this should only take a few seconds.")
          }
        } else {
          let isSettingUp = needsSetup || showsSetup

          HStack(spacing: 0) {
            SidePanel(message: isSettingUp ? "Let's get your Mac ready." : "You're all set.")
            // Overlaps the two screens while one fades into the other.
            ZStack {
              if isSettingUp {
                SetupView()
              } else {
                FirstTimeView()
              }
            }
          }
        }
      }
      .task(id: needsSetup) {
        if needsSetup {
          showsSetup = true
        } else {
          try? await Task.sleep(for: .seconds(1.5))
          withAnimation { showsSetup = needsSetup }
        }
      }
    #endif
  }
}
