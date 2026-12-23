//
//  FakeTunnelSession.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  @preconcurrency import NetworkExtension

  @testable import FirezoneKit

  /// The system between the app and the extension: runs the real `Tunnel` in this
  /// process and keeps the status of the session. On a Mac, `SystemPacketTunnelProvider` creates
  /// it, so what the comments say about the provider applies to it.
  ///
  /// What the comments say about macOS was measured on macOS 27.0. The names in brackets are
  /// the sections of the log in https://github.com/firezone/firezone/pull/17427 that show it.
  /// "Unproven" marks what nobody has measured.
  final class FakeTunnelSession: TunnelProviderSession, PacketTunnelProvider, @unchecked Sendable {
    private let makeTunnel: () -> Tunnel

    private let lock = NSLock()
    private var savedProfile: NETunnelProviderProtocol?
    private var profileIsEnabled = true
    private var currentStatus = NEVPNStatus.invalid
    private var observers: [AsyncStream<NEVPNStatus>.Continuation] = []
    private var lastDisconnectError: NSError?
    private var appliedSettings: NETunnelNetworkSettings?
    private var sentMessages: [ProviderMessage] = []
    private var requestedStarts: [[String: NSObject]] = []
    private var currentTunnel: Tunnel?
    /// Tells the current provider from earlier ones that still have something to report.
    private var tunnelCount = 0

    /// Where macOS acts on what the app and the provider ask for. Neither waits for that: the
    /// status is still the old one when `startTunnel` or `stopTunnel` returns
    /// (`connected-when`).
    private let system = DispatchQueue(label: "dev.firezone.tests.system")
    /// The provider gets one call after another, off the main thread. A `startTunnel` that
    /// blocks delays the stop, but the status is `disconnecting` right away (`blocked-start`).
    private let calls = DispatchQueue(label: "dev.firezone.tests.provider-calls")

    init(makeTunnel: @escaping () -> Tunnel) {
      self.makeTunnel = makeTunnel
    }

    /// The network settings the provider last applied.
    var networkSettings: NETunnelNetworkSettings? { lock.withLock { appliedSettings } }

    /// Why the session last ended, `nil` if someone asked for it.
    var disconnectError: DisconnectError? {
      lock.withLock { lastDisconnectError }.map { DisconnectError($0) }
    }

    /// What the app sent, for a message whose effect needs the app group that tests lack.
    var messages: [ProviderMessage] { lock.withLock { sentMessages } }

    /// The options of every start that macOS did not refuse, also of the ones it drops.
    var starts: [[String: NSObject]] { lock.withLock { requestedStarts } }

    // MARK: - The VPN profile

    var profile: NETunnelProviderProtocol? { lock.withLock { savedProfile } }
    var isEnabled: Bool { lock.withLock { profileIsEnabled } }

    func saveProfile(_ profile: NETunnelProviderProtocol, isEnabled: Bool = true) {
      let isNew = lock.withLock {
        defer { (savedProfile, profileIsEnabled) = (profile, isEnabled) }
        return savedProfile == nil
      }
      if isNew { transition(to: .disconnected) }
    }

    /// The status becomes `invalid`, also while connected (#7680). Unproven: the provider is
    /// stopped with `.configurationRemoved`.
    func removeProfile() {
      lock.withLock { savedProfile = nil }
      system.async {
        self.transition(to: .invalid)
        nonisolated(unsafe) let tunnel = self.releaseTunnel()
        self.calls.async { tunnel?.stop(reason: .configurationRemoved) {} }
      }
    }

    // MARK: - What the app sees

    var status: NEVPNStatus { lock.withLock { currentStatus } }

    func statusUpdates() -> AsyncStream<NEVPNStatus> {
      AsyncStream { continuation in lock.withLock { observers.append(continuation) } }
    }

    /// Finishes every `statusUpdates()`, as an app that quits no longer receives them.
    func endStatusUpdates() {
      lock.withLock {
        for observer in observers { observer.finish() }
        observers.removeAll()
      }
    }

    /// Throws without a saved profile or with a disabled one (`profile`). Unless the session is
    /// disconnected, macOS drops the start and tells nobody (`start-twice`,
    /// `start-during-stop`).
    func startTunnel(
      // swiftlint:disable:next discouraged_optional_collection
      options: [String: Any]?
    ) throws {
      guard profile != nil else { throw NEVPNError(.configurationInvalid) }
      guard isEnabled else { throw NEVPNError(.configurationDisabled) }

      nonisolated(unsafe) let options = options as? [String: NSObject]
      lock.withLock { requestedStarts.append(options ?? [:]) }
      system.async {
        guard self.status == .disconnected else { return }

        self.lock.withLock { self.lastDisconnectError = nil }
        self.transition(to: .connecting)
        self.calls.async { self.runTunnel(options: options) }
      }
    }

    /// The provider is stopped even if its start never completed (`stop-while-connecting`). One
    /// that only answered messages goes away without being stopped (`message-while-stopped`).
    func stopTunnel() {
      system.async {
        guard self.isRunning else {
          if self.status == .disconnected { _ = self.releaseTunnel() }
          return
        }

        self.transition(to: .disconnecting)
        self.calls.async {
          guard let tunnel = self.tunnel else { return }
          // Every stop the probe saw had this reason, also one that `scutil` asked for.
          tunnel.stop(reason: .userInitiated) { [id = self.tunnelID] in
            self.system.async { self.endSession(of: id, with: nil) }
          }
        }
      }
    }

    /// Without a tunnel, macOS creates a provider just to answer, and the status stays the same
    /// (`message-while-stopped`), even if the profile is disabled (`profile`). Messages arrive
    /// on the main thread. Unproven: a message without a saved profile throws.
    func sendProviderMessage(_ messageData: Data, responseHandler: ((Data?) -> Void)?) throws {
      guard profile != nil else { throw NEVPNError(.configurationInvalid) }

      let message = try PropertyListDecoder().decode(ProviderMessage.self, from: messageData)
      lock.withLock { sentMessages.append(message) }

      nonisolated(unsafe) let respond = responseHandler
      calls.async {
        nonisolated(unsafe) let tunnel = self.tunnelForNextCall()
        DispatchQueue.main.async { tunnel.handleMessage(messageData) { respond?($0) } }
      }
    }

    func fetchLastDisconnectError(completionHandler: @escaping @Sendable (Error?) -> Void) {
      completionHandler(lock.withLock { lastDisconnectError })
    }

    // MARK: - What the provider sees

    var protocolConfiguration: NEVPNProtocol { profile ?? NETunnelProviderProtocol() }

    /// The status follows, on any thread (`reasserting`, `reasserting-in-background`).
    /// Unproven: outside a connected session, macOS ignores it.
    var reasserting: Bool {
      get { status == .reasserting }
      set {
        guard [.connected, .reasserting].contains(status) else { return }
        transition(to: newValue ? .reasserting : .connected)
      }
    }

    func setTunnelNetworkSettings(
      _ tunnelNetworkSettings: NETunnelNetworkSettings?,
      completionHandler: (@Sendable ((any Error)?) -> Void)?
    ) {
      lock.withLock { appliedSettings = tunnelNetworkSettings }
      completionHandler?(nil)
    }

    /// Goes straight to `disconnected` and releases the provider without stopping it, whether
    /// there is an error or not (`cancel`, `cancel-with-error`) and also during a start
    /// (`cancel-while-connecting`). Works on any thread (`cancel-in-background`).
    func cancelTunnelWithError(_ error: (any Error)?) {
      nonisolated(unsafe) let error = error
      system.async {
        guard self.isRunning else { return }
        self.endSession(of: self.tunnelID, with: error)
      }
    }

    // MARK: - Running the provider

    private var isRunning: Bool { [.connecting, .connected, .reasserting].contains(status) }

    private var tunnel: Tunnel? { lock.withLock { currentTunnel } }
    private var tunnelID: Int { lock.withLock { tunnelCount } }

    /// Every session gets a new provider, except that a start takes over the one that answered
    /// messages before it (`cancel`).
    private func tunnelForNextCall() -> Tunnel {
      if let tunnel { return tunnel }

      let tunnel = makeTunnel()
      lock.withLock {
        currentTunnel = tunnel
        tunnelCount += 1
      }
      return tunnel
    }

    private func releaseTunnel() -> Tunnel? {
      lock.withLock {
        defer { currentTunnel = nil }
        return currentTunnel
      }
    }

    /// The session is connected once the provider completes its start, not when `startTunnel`
    /// returns or the settings apply (`connected-when`). macOS waits for that for at least ten
    /// minutes (`slow-start`). A provider that fails its start is released without being stopped
    /// (`failed-start`).
    private func runTunnel(
      // swiftlint:disable:next discouraged_optional_collection
      options: [String: NSObject]?
    ) {
      let tunnel = tunnelForNextCall()
      tunnel.start(on: self, options: options) { [id = tunnelID] error in
        self.system.async {
          guard self.tunnelID == id, self.status == .connecting else { return }

          if let error {
            self.endSession(of: id, with: error)
          } else {
            self.transition(to: .connected)
          }
        }
      }
    }

    /// The app gets the error as an `NSError` with the same domain, code and user info
    /// (`failed-start`, `cancel-with-error`), or `nil` if there was none (`cancel`).
    private func endSession(of id: Int, with error: (any Error)?) {
      guard tunnelID == id, releaseTunnel() != nil else { return }

      lock.withLock {
        lastDisconnectError = error.map {
          let error = $0 as NSError
          return NSError(domain: error.domain, code: error.code, userInfo: error.userInfo)
        }
      }
      transition(to: .disconnected)
    }

    private func transition(to newStatus: NEVPNStatus) {
      lock.withLock {
        // Without a profile, there is no session to have another status.
        guard savedProfile != nil || newStatus == .invalid, currentStatus != newStatus else {
          return
        }

        currentStatus = newStatus
        for observer in observers { observer.yield(newStatus) }
      }
    }
  }
#endif
