//
//  ProbeCommand.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if DEBUG
  import ArgumentParser
  import Foundation
  @preconcurrency import NetworkExtension
  import os

  extension FirezoneCLI {
    /// Records how macOS runs a packet tunnel. What it finds is what the fakes in the tests
    /// have to imitate. Needs a build with `PACKET_TUNNEL_PROVIDER_CLASS=ProbeTunnelProvider`.
    struct Probe: AsyncParsableCommand {
      static let configuration = CommandConfiguration(
        commandName: "probe",
        abstract: "Record how macOS starts, stops and talks to a tunnel.",
        discussion: """
          Starts and stops the VPN several times. The events of the app and the extension \
          end up in one timeline: \
          log show --last 10m --style compact --predicate 'subsystem == "dev.firezone.probe"'
          """
      )

      @Argument(help: "The scenarios to run, all but slow-start and remove-profile if omitted.")
      var names: [String] = []

      @MainActor
      func run() async throws {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        guard
          let manager = managers.first(where: { ($0.connection as? NETunnelProviderSession) != nil }
          ),
          let session = manager.connection as? NETunnelProviderSession
        else {
          throw CLIError("No VPN configuration found. Launch Firezone.app to create it.")
        }
        guard session.status == .disconnected else {
          throw CLIError("Disconnect the VPN first, its status is \(session.status.name).")
        }

        let unknown = names.filter { name in !Self.scenarios.contains { $0.name == name } }
        guard unknown.isEmpty else {
          throw CLIError(
            "Unknown scenarios \(unknown), there are \(Self.scenarios.map(\.name)).")
        }

        let recorder = Recorder(manager: manager, session: session)
        recorder.log("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        for scenario in Self.scenarios
        where names.isEmpty
          ? !["slow-start", "remove-profile"].contains(scenario.name)
          : names.contains(scenario.name)
        {
          recorder.log("=== \(scenario.name): \(scenario.question)")
          do {
            try await scenario.run(recorder)
          } catch {
            recorder.log("scenario threw \(Recorder.describe(error))")
          }
          await recorder.settle()
        }
        recorder.log("=== done")
      }
    }
  }

  extension FirezoneCLI.Probe {
    struct Scenario: Sendable {
      let name: String
      let question: String
      let run: @MainActor @Sendable (Recorder) async throws -> Void
    }

    static let scenarios: [Scenario] = [
      Scenario(
        name: "profile", question: "What do an unsaved profile, a load and a disabled one do?"
      ) { probe in
        let new = NETunnelProviderManager()
        probe.log("a new profile is enabled: \(new.isEnabled), \(new.connection.status.name)")
        probe.start(on: new.connection as? NETunnelProviderSession)

        let saved = probe.manager.localizedDescription
        probe.manager.localizedDescription = "unsaved"
        try await probe.manager.loadFromPreferences()
        probe.log(
          "a load discards an unsaved change: \(probe.manager.localizedDescription == saved)")

        let wasEnabled = probe.manager.isEnabled
        try await probe.setEnabled(false)
        probe.start()
        await probe.send("disabled")
        await probe.wait(1)
        try await probe.setEnabled(wasEnabled)
      },
      Scenario(
        name: "message-while-stopped", question: "Who answers a message without a tunnel?"
      ) { probe in
        await probe.send("stopped")
        await probe.wait(2)
        await probe.send("stopped again")
        probe.stop()
        await probe.wait(2)
      },
      Scenario(
        name: "connected-when", question: "Does the status follow the settings or the completion?"
      ) { probe in
        probe.start(["settingsAfter": 2, "completeAfter": 4])
        await probe.wait(1)
        await probe.send("while connecting")
        await probe.wait(5)
        await probe.send("while connected")
        probe.stop()
      },
      Scenario(name: "failed-start", question: "Is a provider that fails its start stopped?") {
        probe in
        probe.start(["completeAfter": 1, "failStart": true])
        await probe.wait(3)
        await probe.send("after the failed start")
      },
      Scenario(name: "cancel", question: "What follows a cancel without an error?") { probe in
        probe.start(["cancelAfter": 2])
        await probe.wait(4)
      },
      Scenario(name: "cancel-with-error", question: "What follows a cancel with an error?") {
        probe in
        probe.start(["cancelAfter": 2, "cancelWithError": true, "stopTakes": 1])
        await probe.wait(5)
      },
      Scenario(name: "cancel-in-background", question: "Does a cancel work off the main thread?") {
        probe in
        probe.start(["cancelAfter": 2, "cancelWithError": true, "cancelOnMain": false])
        await probe.wait(4)
      },
      Scenario(name: "cancel-while-connecting", question: "What does a cancel do to a start?") {
        probe in
        probe.start(["neverComplete": true, "cancelAfter": 1, "cancelWithError": true])
        await probe.wait(3)
      },
      Scenario(name: "stop-while-connecting", question: "Is a start in progress stopped?") {
        probe in
        probe.start(["neverComplete": true])
        await probe.wait(2)
        probe.stop()
      },
      Scenario(name: "slow-start", question: "How long may a start take? Watches for 10 minutes.") {
        probe in
        probe.start(["neverComplete": true])
        await probe.wait(600)
      },
      Scenario(name: "start-during-stop", question: "Does a start wait for the stop?") { probe in
        probe.start(["stopTakes": 3])
        await probe.wait(2)
        probe.stop()
        await probe.wait(1)
        probe.start()
        await probe.wait(6)
        await probe.send("after the second start")
      },
      Scenario(name: "start-twice", question: "Does a start reach a running provider?") { probe in
        probe.start()
        await probe.wait(2)
        probe.start()
        await probe.wait(2)
      },
      Scenario(name: "blocked-start", question: "Does the provider get one call after another?") {
        probe in
        probe.start(["blockStartFor": 4])
        await probe.wait(1)
        async let answer: Void = probe.send("while startTunnel blocks")
        await probe.wait(1)
        probe.stop()
        await answer
      },
      Scenario(name: "reasserting", question: "How does the status follow reasserting?") { probe in
        probe.start(["reassertAfter": 2])
        await probe.wait(5)
      },
      Scenario(
        name: "reasserting-in-background", question: "And when it is set off the main thread?"
      ) { probe in
        probe.start(["reassertAfter": 2, "reassertOnMain": false])
        await probe.wait(5)
      },
      Scenario(
        name: "reasserting-while-connecting", question: "Does reasserting count before connected?"
      ) { probe in
        probe.start(["reassertAfter": 1, "completeAfter": 4])
        await probe.wait(6)
      },
      Scenario(
        name: "reasserting-while-stopping", question: "Does reasserting count during a stop?"
      ) { probe in
        probe.start(["stopTakes": 5])
        await probe.wait(2)
        probe.stop()
        await probe.wait(1)
        await probe.send("reassert on")
        await probe.wait(1)
        await probe.send("reassert off")
        await probe.wait(5)
      },
      Scenario(
        name: "reasserting-while-stopped", question: "Does reasserting count without a tunnel?"
      ) { probe in
        await probe.send("reassert on")
        await probe.wait(2)
        await probe.send("reassert off")
        await probe.wait(1)
        probe.stop()
      },
      Scenario(
        name: "message-without-profile", question: "Does a message need a saved profile?"
      ) { probe in
        let new = NETunnelProviderManager()
        await probe.send("without a configuration", on: new.connection as? NETunnelProviderSession)
        new.protocolConfiguration = probe.copyOfConfiguration()
        await probe.send("unsaved", on: new.connection as? NETunnelProviderSession)
      },
      // Saves the profile again at the end, which macOS asks the user to allow.
      Scenario(
        name: "remove-profile", question: "What do a removal and the first save of a profile do?"
      ) { probe in
        let configuration = probe.copyOfConfiguration()
        let name = probe.manager.localizedDescription
        probe.start(["stopTakes": 1])
        await probe.wait(2)
        probe.log("removeFromPreferences")
        try await probe.manager.removeFromPreferences()
        probe.log("removeFromPreferences returned")
        await probe.wait(3)
        await probe.send("after the removal")
        probe.start()

        let new = NETunnelProviderManager()
        new.protocolConfiguration = configuration
        new.localizedDescription = name
        probe.log("before the first save, enabled: \(new.isEnabled), \(new.connection.status.name)")
        try await new.saveToPreferences()
        probe.log("after the first save, enabled: \(new.isEnabled), \(new.connection.status.name)")
        try await new.loadFromPreferences()
        probe.log("after a load, enabled: \(new.isEnabled), \(new.connection.status.name)")
        for manager in try await NETunnelProviderManager.loadAllFromPreferences() {
          probe.log(
            "a fresh load, enabled: \(manager.isEnabled), \(manager.connection.status.name)")
        }

        new.isEnabled = true
        try await new.saveToPreferences()
        probe.log("the profile is back")
      },
    ]
  }

  /// Drives the VPN profile and logs everything the app gets to see of it.
  @MainActor
  final class Recorder {
    let manager: NETunnelProviderManager
    private let session: NETunnelProviderSession
    private let logger = Logger(subsystem: "dev.firezone.probe", category: "app")
    private var observer: (any NSObjectProtocol)?

    init(manager: NETunnelProviderManager, session: NETunnelProviderSession) {
      self.manager = manager
      self.session = session
      observer = NotificationCenter.default.addObserver(
        forName: .NEVPNStatusDidChange, object: session, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.statusChanged() }
      }
    }

    func log(_ message: String) {
      logger.notice("app: \(message, privacy: .public)")
      print(message)
    }

    func start(_ options: [String: Any] = [:]) {
      start(on: session, options)
    }

    func start(on session: NETunnelProviderSession?, _ options: [String: Any] = [:]) {
      log("startTunnel \(options)")
      do {
        try session?.startTunnel(options: options)
        log("startTunnel returned, status is \(session?.status.name ?? "none")")
      } catch {
        log("startTunnel threw \(Self.describe(error))")
      }
    }

    func stop() {
      log("stopTunnel")
      session.stopTunnel()
      log("stopTunnel returned, status is \(session.status.name)")
    }

    func copyOfConfiguration() -> NEVPNProtocol? {
      manager.protocolConfiguration?.copy() as? NEVPNProtocol
    }

    func send(_ message: String) async {
      await send(message, on: session)
    }

    /// Sends a message and waits up to 10 seconds for the answer.
    func send(_ message: String, on session: NETunnelProviderSession?) async {
      guard let session else { return log("no session to send \"\(message)\" on") }

      log("send \"\(message)\", status is \(session.status.name), \(utunCount()) utun devices")
      let (answers, continuation) = AsyncStream.makeStream(of: String.self)
      do {
        try session.sendProviderMessage(Data(message.utf8)) { answer in
          continuation.yield(answer.map { String(bytes: $0, encoding: .utf8) ?? "?" } ?? "nil")
          continuation.finish()
        }
      } catch {
        log("sendProviderMessage threw \(Self.describe(error))")
        return
      }
      let timeout = Task {
        try await Task.sleep(for: .seconds(10))
        continuation.yield("none within 10 seconds")
        continuation.finish()
      }
      for await answer in answers {
        log("answer to \"\(message)\": \(answer), \(utunCount()) utun devices")
      }
      timeout.cancel()
    }

    func setEnabled(_ enabled: Bool) async throws {
      manager.isEnabled = enabled
      try await manager.saveToPreferences()
      try await manager.loadFromPreferences()
      log("the profile is now enabled: \(manager.isEnabled)")
    }

    func wait(_ seconds: Double) async {
      try? await Task.sleep(for: .seconds(seconds))
    }

    /// Stops what a scenario left running, so that the next one starts from nothing.
    func settle() async {
      if ![.disconnected, .disconnecting, .invalid].contains(session.status) { stop() }
      for _ in 0..<100 where session.status != .disconnected { await wait(0.1) }
      await wait(1)
      log("ends \(session.status.name), \(utunCount()) utun devices")
    }

    private func statusChanged() {
      let status = session.status
      log("status changed to \(status.name)")
      guard status == .disconnected else { return }

      session.fetchLastDisconnectError { [weak self] error in
        let description = error.map(Self.describe) ?? "nil"
        Task { @MainActor in self?.log("last disconnect error: \(description)") }
      }
    }

    nonisolated static func describe(_ error: any Error) -> String {
      let nsError = error as NSError
      return
        "\(type(of: error)), domain \(nsError.domain), code \(nsError.code), \(nsError.userInfo)"
    }

    private func utunCount() -> Int {
      var first: UnsafeMutablePointer<ifaddrs>?
      guard getifaddrs(&first) == 0 else { return -1 }
      defer { freeifaddrs(first) }

      var names: Set<String> = []
      var next = first
      while let interface = next {
        names.insert(String(cString: interface.pointee.ifa_name))
        next = interface.pointee.ifa_next
      }
      return names.filter { $0.hasPrefix("utun") }.count
    }
  }

  extension NEVPNStatus {
    fileprivate var name: String {
      switch self {
      case .invalid: "invalid"
      case .disconnected: "disconnected"
      case .connecting: "connecting"
      case .connected: "connected"
      case .reasserting: "reasserting"
      case .disconnecting: "disconnecting"
      @unknown default: "unknown (\(rawValue))"
      }
    }
  }
#endif
