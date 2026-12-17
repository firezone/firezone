//
//  IPCClient.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
@preconcurrency import NetworkExtension
import SystemPackage

/// The app and CLI use this interface for tunnel commands and updates.
/// NetworkExtension owns the VPN lifecycle. The session's transport carries messages.
@MainActor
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
  public static func start(session: any TunnelSessionProtocol) throws {
    try session.startTunnel(options: nil)
  }

  /// Stops the tunnel if it is running, and waits for the provider to go away.
  ///
  /// `stopTunnel` only asks. The provider is still up for a moment afterwards, so callers
  /// that need it gone rather than going have to wait for the status to follow. Reports
  /// whether there was a running tunnel, so the caller can put back what it took down.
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

  public static func signOut(session: any TunnelSessionProtocol) async throws {
    try await request(.signOut, from: session)

    session.stopTunnel()
  }

  public static func tunnelUpdates(
    session: any TunnelSessionProtocol
  ) -> AsyncStream<TunnelUpdate> {
    session.transport.tunnelUpdates()
  }

  public static func resources(session: any TunnelSessionProtocol) async throws -> ResourceList {
    try await decode(.getResources, from: session)
  }

  public static func status(session: any TunnelSessionProtocol) async throws -> TunnelStatus {
    try await decode(.getStatus, from: session)
  }

  public static func setInternetResourceEnabled(
    session: any TunnelSessionProtocol,
    _ enabled: Bool
  ) async throws {
    try await request(.setInternetResourceEnabled(enabled), from: session)
  }

  static func setLogFilter(session: any TunnelSessionProtocol, _ logFilter: String) async throws {
    try await request(.setLogFilter(logFilter), from: session)
  }

  public static func setAdditionalHostCandidates(
    session: any TunnelSessionProtocol,
    _ ips: [String]
  ) async throws {
    try await request(.setAdditionalHostCandidates(ips), from: session)
  }

  static func manualReset(session: any TunnelSessionProtocol) async throws {
    try await request(.manualReset, from: session)
  }

  static func setForceRelayedConnections(
    session: any TunnelSessionProtocol,
    _ enabled: Bool
  ) async throws {
    try await request(.setForceRelayedConnections(enabled), from: session)
  }

  static func drainFlowLogs(session: any TunnelSessionProtocol) async throws {
    try await request(.drainFlowLogs, from: session)
  }

  static func clearLogs(session: any TunnelSessionProtocol) async throws {
    try await request(.clearLogs, from: session)
  }

  static func getLogFolderSize(session: any TunnelSessionProtocol) async throws -> Int64 {
    guard let data = try await request(.getLogFolderSize, from: session)
    else {
      throw Error.noIPCData
    }

    guard data.count == MemoryLayout<Int64>.size else { throw Error.decodeIPCDataFailed }
    return data.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }
  }

  static func fetchEncodedFirezoneId(session: any TunnelSessionProtocol) async throws -> String? {
    guard let data = try await request(.getEncodedFirezoneId, from: session)
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  #if os(macOS)
    static func exportLogs(session: any TunnelSessionProtocol, fd: FileDescriptor) async throws {
      guard session.status != .invalid else { throw Error.invalidStatus(.invalid) }
      try await session.transport.exportLogs(to: FileHandle(fileDescriptor: fd.rawValue))
    }
  #endif

  private static func decode<Reply: Decodable>(
    _ message: ProviderMessage, from session: any TunnelSessionProtocol
  ) async throws -> Reply {
    guard let data = try await request(message, from: session) else { throw Error.noIPCData }
    do { return try decoder.decode(Reply.self, from: data) } catch {
      throw Error.decodeIPCDataFailed
    }
  }

  @discardableResult
  private static func request(
    _ message: ProviderMessage, from session: any TunnelSessionProtocol
  ) async throws -> Data? {
    guard session.status != .invalid else { throw Error.invalidStatus(.invalid) }
    return try await session.transport.send(message)
  }
}
