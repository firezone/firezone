//
//  ProbeTunnelProvider.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if DEBUG
  import Foundation
  import NetworkExtension
  import os

  /// Logs what macOS asks of a packet tunnel provider, and does what `firezone probe` puts
  /// in the start options. Replaces the real provider in a build with
  /// `PACKET_TUNNEL_PROVIDER_CLASS=ProbeTunnelProvider`.
  final class ProbeTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private static let logger = Logger(subsystem: "dev.firezone.probe", category: "provider")
    private static let instances = OSAllocatedUnfairLock(initialState: 0)

    private let instance: Int
    private let plan = OSAllocatedUnfairLock(initialState: Plan())

    /// All times are in seconds after `startTunnel` was called.
    private struct Plan: Sendable {
      var completeAfter: Double? = 0
      var failStart = false
      var settingsAfter: Double?
      var cancelAfter: Double?
      var cancelWithError = false
      var cancelOnMain = true
      var reassertAfter: Double?
      var reassertOnMain = true
      var blockStartFor: Double = 0
      var stopTakes: Double = 0

      init() {}

      init(_ options: [String: NSObject]) {
        func number(_ key: String) -> Double? { options[key] as? Double }
        func flag(_ key: String, default: Bool = false) -> Bool {
          options[key] as? Bool ?? `default`
        }

        completeAfter = flag("neverComplete") ? nil : number("completeAfter") ?? 0
        failStart = flag("failStart")
        settingsAfter = number("settingsAfter")
        cancelAfter = number("cancelAfter")
        cancelWithError = flag("cancelWithError")
        cancelOnMain = flag("cancelOnMain", default: true)
        reassertAfter = number("reassertAfter")
        reassertOnMain = flag("reassertOnMain", default: true)
        blockStartFor = number("blockStartFor") ?? 0
        stopTakes = number("stopTakes") ?? 0
      }
    }

    override init() {
      instance = Self.instances.withLock {
        $0 += 1
        return $0
      }
      super.init()
      log("init")
    }

    deinit { log("deinit") }

    override func startTunnel(
      // swiftlint:disable:next discouraged_optional_collection - Apple API signature
      options: [String: NSObject]?, completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
      log("startTunnel begins, options: \(options?.keys.sorted().description ?? "nil")")
      let plan = Plan(options ?? [:])
      self.plan.withLock { $0 = plan }

      if plan.blockStartFor > 0 { Thread.sleep(forTimeInterval: plan.blockStartFor) }

      after(plan.settingsAfter, onMain: true) { provider in
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.ipv4Settings = NEIPv4Settings(
          addresses: ["100.64.255.1"], subnetMasks: ["255.255.255.255"])
        provider.log("setTunnelNetworkSettings")
        provider.setTunnelNetworkSettings(settings) { error in
          provider.log("setTunnelNetworkSettings completed, error: \(String(describing: error))")
        }
      }
      after(plan.completeAfter, onMain: true) { provider in
        provider.log("completes the start, error: \(plan.failStart)")
        completionHandler(plan.failStart ? ProbeError.start("because") : nil)
      }
      after(plan.cancelAfter, onMain: plan.cancelOnMain) { provider in
        provider.log("cancelTunnelWithError, error: \(plan.cancelWithError)")
        provider.cancelTunnelWithError(plan.cancelWithError ? ProbeError.cancel("because") : nil)
        provider.log("cancelTunnelWithError returned")
      }
      after(plan.reassertAfter, onMain: plan.reassertOnMain) { provider in
        provider.reasserting = true
        provider.log("set reasserting to true, reads \(provider.reasserting)")
      }
      after(plan.reassertAfter.map { $0 + 1 }, onMain: plan.reassertOnMain) { provider in
        provider.log("before setting reasserting to false, reads \(provider.reasserting)")
        provider.reasserting = false
        provider.log("set reasserting to false, reads \(provider.reasserting)")
      }

      log("startTunnel returns")
    }

    override func stopTunnel(
      with reason: NEProviderStopReason, completionHandler: @escaping @Sendable () -> Void
    ) {
      log("stopTunnel, reason: \(reason.rawValue)")
      after(plan.withLock { $0.stopTakes }, onMain: true) { provider in
        provider.log("completes the stop")
        completionHandler()
      }
    }

    override func handleAppMessage(
      _ messageData: Data, completionHandler: (@Sendable (Data?) -> Void)?
    ) {
      let message = String(bytes: messageData, encoding: .utf8) ?? "?"
      log("handleAppMessage \"\(message)\", wants an answer: \(completionHandler != nil)")
      if message.hasPrefix("reassert ") {
        after(0, onMain: true) { provider in
          provider.reasserting = message == "reassert on"
          provider.log("set reasserting by message, reads \(provider.reasserting)")
        }
      }
      completionHandler?(Data("probe \(instance) in process \(getpid())".utf8))
    }

    private func after(
      _ delay: Double?, onMain: Bool, _ action: @escaping @Sendable (ProbeTunnelProvider) -> Void
    ) {
      guard let delay else { return }
      let queue = onMain ? DispatchQueue.main : .global()
      queue.asyncAfter(deadline: .now() + delay) { action(self) }
    }

    private func log(_ message: String) {
      let queue = String(cString: __dispatch_queue_get_label(nil))
      let thread = Thread.isMainThread ? "main thread" : "queue \(queue)"
      Self.logger.notice(
        "provider \(self.instance) (process \(getpid()), \(thread, privacy: .public)): \(message, privacy: .public)"
      )
    }
  }

  /// A Swift error with a payload, to see what of it reaches the app.
  private enum ProbeError: LocalizedError, CustomNSError {
    case start(String)
    case cancel(String)

    static let errorDomain = "dev.firezone.probe"

    var errorCode: Int {
      switch self {
      case .start: 1
      case .cancel: 2
      }
    }

    var errorUserInfo: [String: Any] {
      switch self {
      case .start(let reason), .cancel(let reason): ["reason": reason, "number": 7]
      }
    }
  }
#endif
