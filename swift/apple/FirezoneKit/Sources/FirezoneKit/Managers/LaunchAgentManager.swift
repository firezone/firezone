import Foundation

#if os(macOS)
  import ServiceManagement
#endif

enum LaunchAgentManager {
  static func syncLaunchAgents() async throws {
    #if os(macOS)
      // `SMAppService.status` and `register()` block on a synchronous XPC round-trip
      // to `smd`. With approachable concurrency, `nonisolated async` functions run on
      // the caller's executor (the MainActor), so run the check-and-register on a
      // single detached task to keep the blocking work off the main thread.
      try await Task.detached(priority: .userInitiated) {
        for service in launchAgents() where !service.status.isRegistered {
          try service.register()
        }
      }.value
    #endif
  }
}

#if os(macOS)
  private func launchAgents() -> [SMAppService] {
    let bundleIdentifier = Bundle.main.bundleIdentifier ?? "dev.firezone.firezone"
    return ["keep-app-running", "keychain-agent"].map {
      SMAppService.agent(plistName: "\(bundleIdentifier).\($0).plist")
    }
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
