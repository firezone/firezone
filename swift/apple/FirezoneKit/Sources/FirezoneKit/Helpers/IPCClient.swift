//
//  IPCClient.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
@preconcurrency import NetworkExtension
import SystemPackage

public enum IPCClient {
  enum Error: LocalizedError {
    case decodeIPCDataFailed
    case noIPCData
    case invalidStatus(NEVPNStatus)

    var errorDescription: String? {
      switch self {
      case .decodeIPCDataFailed:
        return "The tunnel's answer could not be read."
      case .noIPCData:
        return "The tunnel did not answer."
      case .invalidStatus(let status):
        return "The IPC operation couldn't complete because the VPN status is \(status)."
      }
    }
  }

  // Encoder used to send messages to the tunnel
  private static let encoder = PropertyListEncoder()
  private static let decoder = PropertyListDecoder()

  private static let runningStatuses: [NEVPNStatus] = [.connected, .connecting, .reasserting]
  private static let settlingStatuses: [NEVPNStatus] = runningStatuses + [.disconnecting]
  private static let stopTimeout: Duration = .seconds(5)
  private static let stopPollInterval: Duration = .milliseconds(100)

  // The GUI must save providerConfiguration before calling this so any MDM forced
  // overrides are available to the provider.
  // A `nil` token asks the provider to load the saved token. The identity reference
  // pins the optional device certificate the app displayed. New tokens carry their
  // sign-in settings; saved tokens retain the settings stored with them in Keychain.
  @MainActor
  public static func start(
    session: any TunnelSessionProtocol,
    token: String?,
    signInSettings: SignInSettings?,
    identityReference: Data?
  ) throws {
    var options: [String: NSObject] = ["authentication": "tokenAndCertificate" as NSObject]

    if let token {
      options["token"] = token as NSObject
      if let signInSettings {
        options["signInSettings"] = try encoder.encode(signInSettings) as NSObject
      }
    }
    if let identityReference {
      options["identityReference"] = identityReference as NSObject
    }

    try session.startTunnel(options: options)
  }

  /// A start that states no intent, as the system's own starts do: the provider derives the
  /// credentials from the keychain and the profile.
  @MainActor
  public static func start(session: any TunnelSessionProtocol) throws {
    try session.startTunnel(options: nil)
  }

  /// Stops the tunnel if it is running, and waits for the provider to go away.
  ///
  /// `stopTunnel` only asks. The provider is still up for a moment afterwards, so callers
  /// that need it gone rather than going have to wait for the status to follow. Reports
  /// whether there was a running tunnel, so the caller can put back what it took down.
  @MainActor
  public static func stopIfRunning(session: any TunnelSessionProtocol) async -> Bool {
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

  @MainActor
  public static func signOut(session: any TunnelSessionProtocol) async throws {
    let message = ProviderMessage.signOut
    _ = try await request(session: session, message: message)

    session.stopTunnel()
  }

  #if os(macOS)
    @MainActor
    public static func stateUpdates(session: any TunnelSessionProtocol) -> AsyncStream<
      StatePollResponse
    > {
      session.transport.stateUpdates()
    }
  #endif

  /// iOS polls for changes. The CLI requests a single snapshot with an empty hash.
  @MainActor
  public static func pollUpdates(
    session: any TunnelSessionProtocol, currentHash: Data
  ) async throws -> StatePollResponse {
    let message = ProviderMessage.pollUpdates(StatePollRequest(stateHash: currentHash))

    guard let data = try await session.transport.send(message) else {
      throw Error.noIPCData
    }

    guard let response = try? decoder.decode(StatePollResponse.self, from: data) else {
      throw Error.decodeIPCDataFailed
    }

    return response
  }

  @MainActor
  public static func status(session: any TunnelSessionProtocol) async throws -> TunnelStatus {
    #if os(iOS)
      var answer = try await request(session: session, message: .getStatus)
      // A newly started provider can briefly return empty replies.
      for _ in 1..<5 where answer == nil {
        try await Task.sleep(for: .milliseconds(200))
        answer = try await session.transport.send(.getStatus)
      }
    #else
      let answer = try await request(session: session, message: .getStatus)
    #endif

    guard let data = answer else {
      throw Error.noIPCData
    }

    guard let status = try? decoder.decode(TunnelStatus.self, from: data) else {
      throw Error.decodeIPCDataFailed
    }

    return status
  }

  @MainActor
  public static func setInternetResourceEnabled(
    session: any TunnelSessionProtocol,
    _ enabled: Bool
  ) async throws {
    let message = ProviderMessage.setInternetResourceEnabled(enabled)
    _ = try await request(session: session, message: message)
  }

  @MainActor
  static func setLogFilter(session: any TunnelSessionProtocol, _ logFilter: String) async throws {
    let message = ProviderMessage.setLogFilter(logFilter)
    _ = try await request(session: session, message: message)
  }

  @MainActor
  public static func setAdditionalHostCandidates(
    session: any TunnelSessionProtocol,
    _ ips: [String]
  ) async throws {
    let message = ProviderMessage.setAdditionalHostCandidates(ips)
    _ = try await request(session: session, message: message)
  }

  @MainActor
  static func manualReset(session: any TunnelSessionProtocol) async throws {
    _ = try await request(session: session, message: .manualReset)
  }

  @MainActor
  static func setForceRelayedConnections(
    session: any TunnelSessionProtocol,
    _ enabled: Bool
  ) async throws {
    let message = ProviderMessage.setForceRelayedConnections(enabled)
    _ = try await request(session: session, message: message)
  }

  @MainActor
  static func drainFlowLogs(session: any TunnelSessionProtocol) async throws {
    let message = ProviderMessage.drainFlowLogs
    _ = try await request(session: session, message: message)
  }

  // MARK: - Low-level IPC operations

  @MainActor
  static func clearLogs(session: any TunnelSessionProtocol) async throws {
    let message = ProviderMessage.clearLogs
    _ = try await request(session: session, message: message)
  }

  @MainActor
  static func getLogFolderSize(session: any TunnelSessionProtocol) async throws -> Int64 {
    let message = ProviderMessage.getLogFolderSize
    guard let data = try await request(session: session, message: message)
    else {
      throw Error.noIPCData
    }

    guard data.count == MemoryLayout<Int64>.size else { throw Error.decodeIPCDataFailed }
    return data.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }
  }

  @MainActor
  static func fetchEncodedFirezoneId(session: any TunnelSessionProtocol) async throws -> String? {
    guard let data = try await request(session: session, message: .getEncodedFirezoneId)
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  @MainActor
  static func exportLogs(session: any TunnelSessionProtocol, fd: FileDescriptor) async throws {
    guard session.status != .invalid else { throw Error.invalidStatus(.invalid) }
    let transport = session.transport
    while true {
      guard let data = try await transport.send(.exportLogs) else { throw Error.noIPCData }
      guard let chunk = try? decoder.decode(LogChunk.self, from: data) else {
        throw Error.decodeIPCDataFailed
      }

      try fd.writeAll(chunk.data)

      if chunk.done { break }
    }
  }

  @MainActor
  private static func request(
    session: any TunnelSessionProtocol, message: ProviderMessage
  ) async throws -> Data? {
    guard session.status != .invalid else { throw Error.invalidStatus(.invalid) }
    return try await session.transport.send(message)
  }
}
