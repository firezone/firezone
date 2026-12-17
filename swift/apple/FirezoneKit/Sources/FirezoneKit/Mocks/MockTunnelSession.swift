//
//  MockTunnelSession.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if DEBUG
  import Foundation
  @preconcurrency import NetworkExtension

  /// Stands in for the provider behind `NETunnelProviderSession`.
  ///
  /// Answers the app's messages from state a scenario or a test sets, and moves through
  /// the statuses a start or stop would.
  ///
  /// The app drives tunnel sessions from the main actor.
  @MainActor
  final class MockTunnelSession: @preconcurrency TunnelSessionProtocol, IPCTransport {
    private(set) var status: NEVPNStatus

    // A nil resource list means the portal has not sent `init`.
    // swiftlint:disable:next discouraged_optional_collection
    var resources: [Resource]? { didSet { updates?.yield(.resources(resourceList)) } }
    var actorName: String? { didSet { updates?.yield(.session(tunnelStatus)) } }
    var accountSlug: String? { didSet { updates?.yield(.session(tunnelStatus)) } }
    var notifications: [UnreachableResource] = [] {
      didSet { if !notifications.isEmpty { sendNotifications() } }
    }
    /// Drops to zero when a clear is acknowledged, so the settings screen shows the size
    /// a real provider would report afterwards.
    var providerLogFolderSize: Int64

    /// Ends every start the way a provider that cannot bring the tunnel up does: the
    /// status falls back to disconnected with this as the last disconnect error.
    var startFailure: (any Error)?

    /// The options of every tunnel start.
    private(set) var starts: [[String: Any]] = []
    private(set) var messages: [ProviderMessage] = []
    private(set) var stops = 0
    var simulateEmptyReply = false
    private var lastDisconnectError: (any Error)?
    private var statusObservers: [AsyncStream<NEVPNStatus>.Continuation] = []

    init(
      status: NEVPNStatus,
      resources: [Resource]? = nil,  // swiftlint:disable:this discouraged_optional_collection
      actorName: String? = nil,
      providerLogFolderSize: Int64 = 0
    ) {
      self.status = status
      self.resources = resources
      self.actorName = actorName
      self.providerLogFolderSize = providerLogFolderSize
    }

    // swiftlint:disable:next discouraged_optional_collection
    func startTunnel(options: [String: Any]?) throws {
      starts.append(options ?? [:])
      lastDisconnectError = nil
      transition(to: .connecting)

      if let startFailure {
        lastDisconnectError = startFailure
        transition(to: .disconnected)
        return
      }

      transition(to: .connected)
    }

    func statusUpdates() -> AsyncStream<NEVPNStatus> {
      AsyncStream { statusObservers.append($0) }
    }

    func stopTunnel() {
      stops += 1
      guard [.connected, .connecting, .reasserting].contains(status) else { return }

      transition(to: .disconnecting)
      transition(to: .disconnected)
    }

    /// Ends the session the way the provider does when connlib reports a disconnect.
    func disconnect(with error: any Error) {
      lastDisconnectError = error
      transition(to: .disconnected)
    }

    func fetchLastDisconnectError(completionHandler: @escaping @Sendable (Error?) -> Void) {
      completionHandler(lastDisconnectError)
    }

    private var updates: AsyncStream<TunnelUpdate>.Continuation?
    var transport: any IPCTransport { self }

    private var resourceList: ResourceList {
      resources.map(ResourceList.loaded) ?? .loading
    }

    private var tunnelStatus: TunnelStatus {
      if status == .disconnected { return .disconnected }
      guard accountSlug != nil || actorName != nil else { return .connecting }
      return .connected(accountSlug: accountSlug, actorName: actorName)
    }

    func tunnelUpdates() -> AsyncStream<TunnelUpdate> {
      let (stream, continuation) = AsyncStream.makeStream(of: TunnelUpdate.self)
      updates?.finish()
      updates = continuation
      continuation.yield(.session(tunnelStatus))
      continuation.yield(.resources(resourceList))
      continuation.yield(.logStreaming(false))
      sendNotifications()
      return stream
    }

    private func sendNotifications() {
      guard let updates else { return }
      for resource in notifications { updates.yield(.unreachable(resource)) }
      notifications.removeAll()
    }

    #if os(macOS)
      func exportLogs(to file: FileHandle) async throws {
        if simulateEmptyReply { throw IPCClient.Error.noIPCData }
        try file.write(contentsOf: Self.exportedTunnelLogs)
      }
    #endif

    func send(_ message: ProviderMessage) async throws -> Data? {
      messages.append(message)
      if simulateEmptyReply { return nil }

      switch message {
      case .getUpdates:
        // The mock delivers changes directly through tunnelUpdates().
        return nil
      case .getResources:
        return try PropertyListEncoder().encode(resourceList)
      case .getStatus:
        return try PropertyListEncoder().encode(tunnelStatus)
      case .getLogFolderSize:
        return withUnsafeBytes(of: providerLogFolderSize) { Data($0) }
      case .clearLogs:
        providerLogFolderSize = 0
        return nil
      case .setInternetResourceEnabled, .setLogFilter, .setAdditionalHostCandidates, .manualReset,
        .setForceRelayedConnections, .signOut, .getEncodedFirezoneId, .drainFlowLogs:
        return nil
      }
    }

    private func transition(to newStatus: NEVPNStatus) {
      status = newStatus

      for observer in statusObservers {
        observer.yield(newStatus)
      }
    }

    /// The provider streams the bytes of a ZIP archive, so answer with the smallest
    /// valid one: an empty end-of-central-directory record. An export produced against
    /// the mock then unzips cleanly.
    private static let exportedTunnelLogs = Data(
      [0x50, 0x4B, 0x05, 0x06] + [UInt8](repeating: 0, count: 18)
    )
  }

  @MainActor
  final class MockTunnelProviderManager: TunnelProviderManager {
    var isEnabled = true
    var localizedDescription: String? = VPNConfigurationManager.bundleDescription
    var protocolConfiguration: NEVPNProtocol?
    var tunnelSession: (any TunnelSessionProtocol)? { session }
    // Only the system would read this, to launch the extension; the mock never talks to
    // the system, so the shipped identifier serves as well as a derived one.
    let extensionBundleIdentifier = "dev.firezone.firezone.network-extension"

    let session: MockTunnelSession

    init(session: MockTunnelSession, configuration: Configuration) {
      self.session = session

      let proto = NETunnelProviderProtocol()
      proto.providerConfiguration = configuration.toProviderConfiguration()
      proto.providerBundleIdentifier = extensionBundleIdentifier
      proto.serverAddress = "Firezone"
      protocolConfiguration = proto
    }

    func saveToPreferences() async throws {}
    func loadFromPreferences() async throws {}
  }

  /// Both factory methods hand back the same manager, so session identity survives a
  /// reload and `Store` can subscribe to one mock session for the life of the app.
  @MainActor
  final class MockTunnelProviderManagerFactory: TunnelProviderManagerFactory {
    private let manager: MockTunnelProviderManager
    private let isInstalled: Bool

    /// `installed` says whether a load finds the configuration; creating one hands it
    /// out either way.
    init(manager: MockTunnelProviderManager, installed: Bool = true) {
      self.manager = manager
      self.isInstalled = installed
    }

    func loadAllFromPreferences() async throws -> [any TunnelProviderManager] {
      isInstalled ? [manager] : []
    }

    func createManager() -> any TunnelProviderManager { manager }
  }
#endif
