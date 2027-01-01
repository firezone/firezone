import Foundation

#if os(macOS)
  import AppKit
  import ServiceManagement
#endif

public enum LaunchAgentManager {
  static func syncLaunchAgents() async throws {
    try await register(["keep-app-running", "keychain-agent"])
  }

  /// Only the agent that serves the user's token to the tunnel, not the one that keeps the
  /// app running.
  public static func syncKeychainAgent() async throws {
    try await register(["keychain-agent"])
  }

  #if os(macOS)
    @MainActor private static var isRepairing = false

    /// Registers the launch agents again if the keychain agent should be running but isn't.
    ///
    /// After the app was deleted and installed again, launchd fails to start the agents of the
    /// deleted copy although macOS still reports them as enabled.
    @MainActor
    public static func maybeRepairKeychainAgent() async throws {
      // The agents only run in a login session on the desktop, which an SSH session isn't.
      guard !isRepairing, CGSessionCopyCurrentDictionary() != nil else { return }
      isRepairing = true
      defer { isRepairing = false }

      try await Task.detached(priority: .userInitiated) {
        for agent in launchAgents(["keychain-agent"]) where agent.status == .enabled {
          // Starting it takes a moment, for example after an update.
          for _ in 0..<10 {
            if isKeychainAgentRunning() { return }
            try await Task.sleep(for: .seconds(1))
          }

          Log.info("The keychain agent isn't running, registering the launch agents again")
          for service in launchAgents(["keychain-agent", "keep-app-running"])
          where service.status == .enabled {
            try await service.unregister()
            try service.register()
          }
        }
      }.value
    }
  #endif

  private static func register(_ names: [String]) async throws {
    #if os(macOS)
      // `SMAppService.status` and `register()` block on a synchronous XPC round-trip
      // to `smd`. With approachable concurrency, `nonisolated async` functions run on
      // the caller's executor (the MainActor), so run the check-and-register on a
      // single detached task to keep the blocking work off the main thread.
      try await Task.detached(priority: .userInitiated) {
        for service in launchAgents(names) where !service.status.isRegistered {
          try service.register()
        }
      }.value
    #endif
  }
}

#if os(macOS)
  private var appBundleIdentifier: String {
    Bundle.main.bundleIdentifier ?? "dev.firezone.firezone"
  }

  private func launchAgents(_ names: [String]) -> [SMAppService] {
    names.map {
      SMAppService.agent(plistName: "\(appBundleIdentifier).\($0).plist")
    }
  }

  private func isKeychainAgentRunning() -> Bool {
    !NSRunningApplication.runningApplications(
      withBundleIdentifier: "\(appBundleIdentifier).keychain-agent"
    ).isEmpty
  }

  extension SMAppService.Status {
    var isRegistered: Bool {
      switch self {
      case .enabled, .requiresApproval:
        return true
      case .notRegistered, .notFound:
        return false
      @unknown default:
        return false
      }
    }
  }
#endif
