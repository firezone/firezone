//
//  TunnelController+Session.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
@preconcurrency import NetworkExtension
import SystemPackage

// TODO: Use a more abstract IPC protocol to make this less terse

extension TunnelController {
  // Encoder used to send messages to the tunnel
  nonisolated private static let encoder = PropertyListEncoder()
  nonisolated private static let decoder = PropertyListDecoder()

  private static let runningStatuses: [NEVPNStatus] = [.connected, .connecting, .reasserting]
  private static let settlingStatuses: [NEVPNStatus] = runningStatuses + [.disconnecting]
  private static let stopTimeout: Duration = .seconds(5)
  private static let stopPollInterval: Duration = .milliseconds(100)
  private static let statusAttempts = 5
  private static let statusRetryInterval: Duration = .milliseconds(200)

  /// What the system says about the tunnel, `invalid` when there is no session to ask.
  ///
  /// Unlike `status()`, this does not involve the extension.
  public var vpnStatus: NEVPNStatus {
    (try? session().status) ?? .invalid
  }

  public var isRunning: Bool { Self.runningStatuses.contains(vpnStatus) }

  /// Every status the session takes on from now, in order.
  public func statusUpdates() throws -> AsyncStream<NEVPNStatus> {
    try session().statusUpdates()
  }

  /// Reports no error when there is no session that could have ended with one.
  public func fetchLastDisconnectError(
    completionHandler: @escaping @Sendable ((any Swift.Error)?) -> Void
  ) {
    guard let session = try? session() else { return completionHandler(nil) }

    session.fetchLastDisconnectError(completionHandler: completionHandler)
  }

  // The GUI must save providerConfiguration before calling this so any MDM forced
  // overrides are available to the provider.
  // The provider loads the token itself. The identity reference pins the optional
  // device certificate the app displayed.
  public func start(identityReference: Data?) throws {
    var options: [String: NSObject] = ["authentication": "tokenAndCertificate" as NSObject]

    if let identityReference {
      options["identityReference"] = identityReference as NSObject
    }

    try session().startTunnel(options: options)
  }

  /// A start that states no intent, as the system's own starts do: the provider derives the
  /// credentials from the keychain and the profile.
  public func start() throws {
    try session().startTunnel(options: nil)
  }

  /// Asks the tunnel to stop, without waiting for it. No session is no tunnel to stop.
  public func stop() {
    try? session().stopTunnel()
  }

  /// Stops the tunnel if it is running, and waits for the provider to go away.
  ///
  /// `stopTunnel` only asks. The provider is still up for a moment afterwards, so callers
  /// that need it gone rather than going have to wait for the status to follow. Reports
  /// whether there was a running tunnel, so the caller can put back what it took down.
  public func stopIfRunning() async throws -> Bool {
    try await Self.stopIfRunning(session())
  }

  private static func stopIfRunning(_ session: any TunnelProviderSession) async -> Bool {
    let wasRunning = runningStatuses.contains(session.status)

    if wasRunning {
      session.stopTunnel()
    }

    var waited: Duration = .zero
    while !Task.isCancelled, settlingStatuses.contains(session.status), waited < stopTimeout {
      try? await Task.sleep(for: stopPollInterval)
      waited += stopPollInterval
    }

    return wasRunning
  }

  public func signOut() async throws {
    let message = ProviderMessage.signOut
    _ = try await sendProviderMessage(message)

    stop()
  }

  public func pollUpdates(currentHash: Data) async throws -> StatePollResponse {
    let message = ProviderMessage.pollUpdates(StatePollRequest(stateHash: currentHash))

    guard let data = try await sendProviderMessage(message, cycleStartIfStopped: false) else {
      throw Error.noIPCData
    }

    guard let response = try? Self.decoder.decode(StatePollResponse.self, from: data) else {
      throw Error.decodeIPCDataFailed
    }

    return response
  }

  /// Asks the extension what it knows about the session.
  ///
  /// By default a stopped tunnel is woken for the answer and stopped again, so the
  /// caller gets a statement from the extension either way rather than guessing from
  /// its silence. A caller that only wants to hear from a running tunnel opts out.
  public func status(wakeIfStopped: Bool = true) async throws -> TunnelStatus {
    let answer = try await withProvider(wakeIfStopped: wakeIfStopped) { session in
      var answer = try await send(.getStatus, to: session)

      // The extension answers empty for a moment after it has started or been replaced.
      for _ in 1..<Self.statusAttempts where answer == nil {
        try await Task.sleep(for: Self.statusRetryInterval)
        answer = try await send(.getStatus, to: session)
      }

      return answer
    }

    guard let data = answer else {
      throw Error.noIPCData
    }

    guard let status = try? Self.decoder.decode(TunnelStatus.self, from: data) else {
      throw Error.decodeIPCDataFailed
    }

    return status
  }

  public func setInternetResourceEnabled(_ enabled: Bool) async throws {
    let message = ProviderMessage.setInternetResourceEnabled(enabled)
    _ = try await sendProviderMessage(message)
  }

  func setLogFilter(_ logFilter: String) async throws {
    let message = ProviderMessage.setLogFilter(logFilter)
    _ = try await sendProviderMessage(message)
  }

  public func setAdditionalHostCandidates(_ ips: [String]) async throws {
    let message = ProviderMessage.setAdditionalHostCandidates(ips)
    _ = try await sendProviderMessage(message)
  }

  func manualReset() async throws {
    _ = try await sendProviderMessage(.manualReset)
  }

  func setForceRelayedConnections(_ enabled: Bool) async throws {
    let message = ProviderMessage.setForceRelayedConnections(enabled)
    _ = try await sendProviderMessage(message)
  }

  func drainFlowLogs() async throws {
    let message = ProviderMessage.drainFlowLogs
    _ = try await sendProviderMessage(message)
  }

  // MARK: - Low-level IPC operations

  func clearLogs() async throws {
    let message = ProviderMessage.clearLogs
    _ = try await sendProviderMessage(message)
  }

  func getLogFolderSize() async throws -> Int64 {
    let message = ProviderMessage.getLogFolderSize
    guard let data = try await sendProviderMessage(message)
    else {
      throw Error.noIPCData
    }

    return data.withUnsafeBytes { rawBuffer in
      rawBuffer.load(as: Int64.self)
    }
  }

  func fetchEncodedFirezoneId() async throws -> String? {
    guard let data = try await sendProviderMessage(.getEncodedFirezoneId)
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  func exportLogs(fd: FileDescriptor) async throws {
    let message = ProviderMessage.exportLogs
    let encodedMessage = try Self.encoder.encode(message)

    func nextChunk(from session: any TunnelProviderSession) async throws -> LogChunk {
      try await withCheckedThrowingContinuation { continuation in
        do {
          try session.sendProviderMessage(encodedMessage) { data in
            guard let data else {
              return continuation.resume(throwing: Error.noIPCData)
            }
            guard let chunk = try? Self.decoder.decode(LogChunk.self, from: data) else {
              return continuation.resume(throwing: Error.decodeIPCDataFailed)
            }
            continuation.resume(returning: chunk)
          }
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }

    try await withProvider { session in
      while true {
        let chunk = try await nextChunk(from: session)

        try fd.writeAll(chunk.data)

        if chunk.done { break }
      }
    }
  }

  /// Sends `message` to the provider, waking a stopped tunnel first if asked to.
  ///
  /// Polling opts out: cycle-starting from the poll loop would wake the extension
  /// without a tunnel behind it, and the stop that follows churns the VPN status,
  /// which starts the loop over again.
  private func sendProviderMessage(
    _ message: ProviderMessage,
    cycleStartIfStopped: Bool = true
  ) async throws -> Data? {
    try await withProvider(wakeIfStopped: cycleStartIfStopped) { session in
      try await send(message, to: session)
    }
  }

  /// Wakes a stopped tunnel, runs `body`, and stops the tunnel again if it was woken.
  ///
  /// Returns once that stop is complete: macOS silently drops a start that arrives before.
  private func withProvider<Answer: Sendable>(
    wakeIfStopped: Bool = true,
    _ body: @MainActor (any TunnelProviderSession) async throws -> Answer
  ) async throws -> Answer {
    let session = try self.session()
    let wasWoken = wakeIfStopped ? try await maybeCycleStart(session) : false

    do {
      let answer = try await body(session)
      if wasWoken { _ = await Self.stopIfRunning(session) }
      return answer
    } catch {
      if wasWoken { _ = await Self.stopIfRunning(session) }
      throw error
    }
  }

  private func send(
    _ message: ProviderMessage, to session: any TunnelProviderSession
  ) async throws -> Data? {
    try await withCheckedThrowingContinuation { continuation in
      do {
        try session.sendProviderMessage(Self.encoder.encode(message)) { data in
          continuation.resume(returning: data)
        }
      } catch {
        continuation.resume(throwing: error)
      }
    }
  }

  /// On macOS, the tunnel needs to be in a connected, connecting, or reasserting state for the utun to be removed
  /// upon stopTunnel. We do this by ensuring the tunnel is "started" prior to any IPC call. If so, we return true
  /// so that the caller may stop the tunnel afterwards.
  private func maybeCycleStart(_ session: any TunnelProviderSession) async throws -> Bool {
    if session.status == .invalid {
      throw Error.invalidStatus(session.status)
    }

    #if os(macOS)
      if [.disconnected, .disconnecting].contains(session.status) {
        let options: [String: NSObject] = [
          "cycleStart": true as NSObject
        ]

        try session.startTunnel(options: options)

        // Give the system some time to start the tunnel (100ms)
        try await Task.sleep(nanoseconds: 100_000_000)

        return true
      }
    #endif

    return false
  }
}
