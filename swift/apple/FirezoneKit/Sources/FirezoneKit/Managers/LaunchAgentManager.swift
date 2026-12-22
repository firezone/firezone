#if os(macOS)
  import AppKit
  import ServiceManagement

  /// The launch agent through which launchd keeps the app running.
  public enum LaunchAgentManager {
    /// Whether this build runs under launchd. Debug builds always run as a normal app.
    public static let isEnabled: Bool = {
      #if DEBUG
        return false
      #else
        return true
      #endif
    }()

    /// Whether launchd started this copy of the app, rather than the user.
    public static let isLaunchdCopy =
      isEnabled && CommandLine.arguments.contains("--background")

    /// Registers the agent, unless the user has disabled it, and returns whether launchd
    /// keeps the app running.
    ///
    /// `restart` registers an enabled agent again. Releases that used it to start a helper
    /// leave launchd running that helper, until the agent is registered again.
    @discardableResult
    public static func register(restart: Bool = false) async -> Bool {
      guard isEnabled else { return false }

      // `SMAppService` blocks on a synchronous XPC round-trip to `smd`. With approachable
      // concurrency, `nonisolated async` functions run on the caller's executor, so a
      // detached task keeps that off the main thread.
      return await Task.detached(priority: .userInitiated) {
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? "dev.firezone.firezone"
        let agent = SMAppService.agent(plistName: "\(bundleIdentifier).keep-app-running.plist")
        do {
          if restart, agent.status == .enabled { try await agent.unregister() }
          if agent.status == .notRegistered || agent.status == .notFound {
            try agent.register()
            Log.info("Registered the launch agent")
          }
        } catch {
          Log.warning("Could not register the launch agent: \(error)")
        }
        let status = agent.status
        Log.info("Launch agent status: \(status.rawValue)")
        return status == .enabled
      }.value
    }

    /// Removes the login item with which older releases started the app at login.
    public static func removeLoginItem() async {
      await Task.detached(priority: .utility) {
        guard SMAppService.mainApp.status == .enabled else { return }
        do {
          try await SMAppService.mainApp.unregister()
        } catch {
          Log.warning("Could not remove the login item: \(error)")
        }
      }.value
    }

    /// The other copies of the app in this login session.
    @MainActor
    public static func otherCopies() -> Set<pid_t> {
      guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return [] }
      let copies = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
      return Set(copies.filter { !$0.isTerminated }.map { $0.processIdentifier })
        .subtracting([getpid()])
    }

    /// Whether the app on disk has another build version than this process.
    ///
    /// An installer may be writing the file, so one that can't be read is no change.
    public static func isOutdated() -> Bool {
      let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")
      guard let data = try? Data(contentsOf: url),
        let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
        let onDisk = (plist as? [String: Any])?["CFBundleVersion"] as? String
      else { return false }

      return onDisk != Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    }
  }

  /// Decides which copy of the app runs, so that two never do side by side.
  ///
  /// The launchd copy stays, and waits until it is alone. A copy the user opened exits once
  /// another has been there for a moment. The one with the highest pid takes longer, so one
  /// of several is left even without a launchd copy.
  public struct CopyArbiter {
    public enum Decision: Equatable {
      case run, wait
      /// Exit in favour of the other copy.
      case yield
      /// Exit in favour of the version on disk.
      case replace
    }

    private let isLaunchdCopy: Bool
    private let pid: pid_t
    private let expectsLaunchdCopy: Bool
    private var others: Set<pid_t> = []
    private var othersChangedAt: ContinuousClock.Instant

    public init(
      isLaunchdCopy: Bool, pid: pid_t, expectsLaunchdCopy: Bool, now: ContinuousClock.Instant
    ) {
      self.isLaunchdCopy = isLaunchdCopy
      self.pid = pid
      self.expectsLaunchdCopy = expectsLaunchdCopy
      self.othersChangedAt = now
    }

    public mutating func decide(
      others: Set<pid_t>, isOutdated: Bool, now: ContinuousClock.Instant
    ) -> Decision {
      if others != self.others {
        self.others = others
        othersChangedAt = now
      }
      let elapsed = now - othersChangedAt

      if isOutdated, isLaunchdCopy || !others.isEmpty { return .replace }
      if others.isEmpty {
        return expectsLaunchdCopy && elapsed < .seconds(3) ? .wait : .run
      }
      if isLaunchdCopy { return .wait }

      let hasHighestPID = others.allSatisfy { $0 < pid }
      return elapsed < .seconds(hasHighestPID ? 2 : 1) ? .wait : .yield
    }
  }
#endif
