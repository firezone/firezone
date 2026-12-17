//
//  PacketTunnelProvider.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import FirezoneKit
import NetworkExtension
import System
import os

class PacketTunnelProvider: NEPacketTunnelProvider {
  private var adapter: Adapter?
  /// Task for consuming commands from Adapter. Uses CancellableTask for RAII cleanup.
  private var commandConsumerTask: CancellableTask?

  enum LogExportState {
    case inProgress(TunnelLogArchive)
    case idle
  }

  private var getLogFolderSizeTask: CancellableTask?
  private var logCleanupTask: CancellableTask?

  private var logExportState: LogExportState = .idle

  #if os(macOS)
    /// A start without a credential that waits for an app to send one.
    private struct CredentialRequest {
      let identityReference: Data?
      let timeout: DispatchWorkItem
    }

    private static let credentialTimeout: DispatchTimeInterval = .seconds(15)
    private var credentialRequest: CredentialRequest?
  #endif
  // swiftlint:disable:next no_userdefaults_standard - NetworkExtension DI entry point uses shared UserDefaults store
  private let defaults = UserDefaults.standard

  override init() {
    // Initialize Telemetry as early as possible.
    // Disable app hang tracking because Network Extensions legitimately block
    // on mach_msg when idle, causing false positive reports.
    Telemetry.start(enableAppHangTracking: false)

    startTelemetry()

    // A cycle start wakes this process only to drain flow logs, so it never
    // reaches `connect`. Configure the logger here so that work is not silent.
    do {
      try configureLogger(
        logDir: SharedAccess.connlibLogFolderURL?.path ?? "/tmp/firezone",
        logFilter: ConfigurationDefaults.logFilter,
        flowLogsDir: SharedAccess.flowLogsFolderURL?.path
      )
    } catch {
      Log.error(error)
    }

    super.init()

    // Log version information immediately on startup
    let version =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    let bundleId = Bundle.main.bundleIdentifier ?? "unknown"
    Log.info(
      "NetworkExtension starting - Version: \(version), Build: \(build), Bundle ID: \(bundleId)")

    migrateFirezoneId()

    #if os(macOS)
      // Tokens live in each user's own keychain, so one left in the System keychain is
      // never read.
      do { try Token.delete() } catch { Log.error(error) }
    #endif
  }

  deinit {
    stopTelemetry()
  }

  override func startTunnel(
    // swiftlint:disable:next discouraged_optional_collection - Apple API signature
    options: [String: NSObject]?,
    completionHandler: @escaping @Sendable (Error?) -> Void
  ) {
    // Dummy start to attach a utun for cleanup later
    if options?["cycleStart"] as? Bool == true {
      Log.info("Cycle start requested - extension awakened and temporarily starting tunnel")
      completionHandler(nil)
      return
    }

    // Log version on actual tunnel start
    let version =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    Log.info("Starting tunnel - Version: \(version), Build: \(build)")

    // The profile's own identity reference, the fallback when the app pinned none.
    let profileIdentityReference =
      (protocolConfiguration as? NETunnelProviderProtocol)?.identityReference
    let identityReference =
      options?["identityReference"] as? Data ?? profileIdentityReference

    Log.info(
      "VPN client certificate "
        + (identityReference.map { "will be presented (\($0.count) bytes)" }
          ?? "will not be presented"))

    let passedCredential: TunnelCredential?
    do {
      passedCredential = try TunnelCredential(startOptions: options)
    } catch {
      Log.error(error)
      completionHandler(PacketTunnelProviderError.providerConfigurationIsInvalid)
      return
    }

    #if os(macOS)
      // Starts from System Settings or on demand carry no options, and only the users'
      // apps hold tokens, so the tunnel comes up idle and asks them for one.
      guard let passedCredential, let token = Token(passedCredential) else {
        completionHandler(nil)
        waitForCredential(identityReference: identityReference)
        return
      }

      connect(
        token: token,
        identityReference: identityReference,
        completionHandler: completionHandler
      )
    #else
      // Keychain access is thread-safe, so the token loads synchronously. Every
      // session requires one, including starts initiated by the system or an older app.
      guard let token = passedCredential.flatMap({ Token($0) }) ?? loadSavedToken() else {
        completionHandler(PacketTunnelProviderError.credentialNotConfigured)
        return
      }

      // Save new tokens and legacy tokens without settings only after the portal accepts them.
      let needsTokenSave = passedCredential != nil || token.signInSettings == nil
      let onAccepted: (@Sendable (Token) -> Void)? =
        needsTokenSave ? { PacketTunnelProvider.handleTokenSave($0) } : nil

      connect(
        token: token,
        identityReference: identityReference,
        onAccepted: onAccepted,
        completionHandler: completionHandler
      )
    #endif
  }

  #if os(macOS)
    /// Waits for an app to send a credential, reasserting until one arrives.
    ///
    /// Nothing else reasserts a tunnel without a session, so `.reasserting` is how the
    /// users' apps learn that it waits for them.
    private func waitForCredential(identityReference: Data?) {
      Log.info("Started without a credential, waiting for an app to send one")

      let bridge = PacketTunnelProviderActorBridge(self)
      let timeout = DispatchWorkItem { bridge.credentialTimedOut() }
      credentialRequest = CredentialRequest(
        identityReference: identityReference, timeout: timeout)
      bridge.handle(.setReasserting(true))
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.credentialTimeout, execute: timeout)
    }

    private func receive(_ credential: TunnelCredential) -> CredentialReply {
      guard let request = credentialRequest, let token = Token(credential) else {
        Log.debug("Ignoring a credential the tunnel is not waiting for")
        return .alreadyHasSession
      }

      request.timeout.cancel()
      credentialRequest = nil
      Log.info("Received a credential from an app, connecting")

      let bridge = PacketTunnelProviderActorBridge(self)
      connect(token: token, identityReference: request.identityReference) { error in
        guard let error else {
          bridge.handle(.setReasserting(false))
          return
        }

        bridge.cancelTunnel(with: error)
      }

      return .accepted
    }

    fileprivate func credentialTimedOut() {
      guard credentialRequest != nil else { return }

      credentialRequest = nil
      Log.info("No app sent a credential, stopping")
      cancelTunnelWithError(PacketTunnelProviderError.credentialNotConfigured)
    }
  #endif

  #if os(iOS)
    private func loadSavedToken() -> Token? {
      do { return try Token.load() } catch { Log.error(error) }
      return nil
    }
  #endif

  private func connect(
    token: Token,
    identityReference: Data?,
    onAccepted: (@Sendable (Token) -> Void)? = nil,
    completionHandler: @escaping @Sendable (Error?) -> Void
  ) {
    var token = token

    // The firezone id should be initialized by now
    guard let rawId = defaults.string(forKey: "firezoneId")
    else {
      completionHandler(PacketTunnelProviderError.firezoneIdIsInvalid)
      return
    }
    let firezoneId = FirezoneId(uuid: rawId)

    let providerConfiguration: [String: String]
    do {
      providerConfiguration = try loadProviderConfiguration()
    } catch {
      completionHandler(PacketTunnelProviderError.providerConfigurationIsInvalid)
      return
    }

    let signInSettings =
      token.signInSettings
      ?? SignInSettings(
        accountSlug: providerConfiguration.withMDMOverride(forKey: Configuration.Keys.accountSlug)
          ?? ConfigurationDefaults.accountSlug,
        authURL: providerConfiguration[Configuration.Keys.authURL]
          ?? ConfigurationDefaults.authURL,
        apiURL: providerConfiguration.withMDMOverride(forKey: Configuration.Keys.apiURL)
          ?? ConfigurationDefaults.apiURL
      )
    let profileIsManaged =
      (protocolConfiguration as? NETunnelProviderProtocol)?.isManagedProfile ?? false
    if signInSettings.differsFromManaged(
      in: providerConfiguration, profileIsManaged: profileIsManaged)
    {
      Log.info("Sign-in settings differ from the managed settings, signing out")
      #if os(macOS)
        completionHandler(PacketTunnelProviderError.signInSettingsChanged)
      #else
        do { try Token.delete() } catch { Log.error(error) }
        completionHandler(PacketTunnelProviderError.credentialNotConfigured)
      #endif
      return
    }
    token.signInSettings = signInSettings
    let apiURL = signInSettings.apiURL
    let logFilter =
      providerConfiguration.withMDMOverride(forKey: Configuration.Keys.logFilter)
      ?? ConfigurationDefaults.logFilter
    let internetResourceEnabled = Configuration.parseBool(
      providerConfiguration[Configuration.Keys.internetResourceEnabled],
      default: ConfigurationDefaults.internetResourceEnabled
    )
    let additionalHostCandidates =
      (providerConfiguration[Configuration.Keys.additionalHostCandidates]
      ?? ConfigurationDefaults.additionalHostCandidates)
      .split(separator: ",")
      .map(String.init)

    Telemetry.setEnvironmentOrClose(apiURL)

    // Create command channel for Adapter -> Provider communication
    let (commandSender, commandReceiver): (Sender<ProviderCommand>, Receiver<ProviderCommand>) =
      Channel.create()

    let adapter = Adapter(
      apiURL: apiURL,
      token: token,
      deviceId: firezoneId.uuid,
      logFilter: logFilter,
      internetResourceEnabled: internetResourceEnabled,
      additionalHostCandidates: additionalHostCandidates,
      identityReference: identityReference,
      providerCommandSender: commandSender
    )

    // Store adapter reference so it's accessible to stopTunnel()
    self.adapter = adapter

    // Start command consumer loop
    let handler = PacketTunnelProviderActorBridge(self)
    commandConsumerTask = CancellableTask { @Sendable in
      for await command in commandReceiver.stream {
        handler.handle(command)
      }
      Log.log("Provider command consumer finished")
    }

    // Start the adapter asynchronously. The Task only captures Sendable values:
    // - adapter: actor (Sendable)
    // - completionHandler: @Sendable
    // - token: Token (Sendable)
    Task { @Sendable [token] in
      do {
        try await adapter.start()
        onAccepted?(token)
        completionHandler(nil)
      } catch {
        Log.error(error)
        completionHandler(error)
      }
    }
  }

  private func loadProviderConfiguration() throws -> [String: String] {
    guard let protocolConfiguration = protocolConfiguration as? NETunnelProviderProtocol
    else { throw PacketTunnelProviderError.providerConfigurationIsInvalid }

    guard let raw = protocolConfiguration.providerConfiguration else { return [:] }
    guard let typed = raw as? [String: String] else {
      throw PacketTunnelProviderError.providerConfigurationIsInvalid
    }
    return typed
  }

  // Overridden only to log: the system's sleep and wake callbacks are otherwise silent.
  override func sleep(completionHandler: @escaping @Sendable () -> Void) {
    Log.log("sleep")

    completionHandler()
  }

  override func wake() {
    Log.log("wake")
  }

  // This can be called by the system, or initiated by connlib.
  // When called by the system, we call Adapter.stop() from here.
  // When initiated by connlib, we've already called stop() there.
  override func stopTunnel(
    with reason: NEProviderStopReason, completionHandler: @escaping @Sendable () -> Void
  ) {
    Log.log("stopTunnel: Reason: \(Self.describe(reason))")

    logCleanupTask = nil

    #if os(macOS)
      credentialRequest?.timeout.cancel()
      credentialRequest = nil
    #endif

    // Cancel command consumer - CancellableTask handles cancellation on deinit
    commandConsumerTask = nil

    // handles both connlib-initiated and user-initiated stops
    let adapter = self.adapter
    Task { @Sendable in
      await adapter?.stop()
      completionHandler()
    }
  }

  /// Names a stop reason, which otherwise logs as `NEProviderStopReason(rawValue: 1)`.
  ///
  /// `userInitiated` is the one worth recognising on sight: it means something asked the
  /// session to stop rather than the tunnel failing, so the cause is in the app, not here.
  private static func describe(_ reason: NEProviderStopReason) -> String {
    let name =
      switch reason {
      case .none: "none"
      case .userInitiated: "userInitiated"
      case .providerFailed: "providerFailed"
      case .noNetworkAvailable: "noNetworkAvailable"
      case .unrecoverableNetworkChange: "unrecoverableNetworkChange"
      case .providerDisabled: "providerDisabled"
      case .authenticationCanceled: "authenticationCanceled"
      case .configurationFailed: "configurationFailed"
      case .idleTimeout: "idleTimeout"
      case .configurationDisabled: "configurationDisabled"
      case .configurationRemoved: "configurationRemoved"
      case .superceded: "superceded"
      case .userLogout: "userLogout"
      case .userSwitch: "userSwitch"
      case .connectionFailed: "connectionFailed"
      case .sleep: "sleep"
      case .appUpdate: "appUpdate"
      case .internalError: "internalError"
      @unknown default: "unknown"
      }

    return "\(name) (\(reason.rawValue))"
  }

  // It would be helpful to be able to encapsulate Errors here. To do that
  // we need to update ProviderMessage to encode/decode Result to and from Data.
  // TODO: Move to a more abstract IPC protocol
  override func handleAppMessage(
    _ message: Data, completionHandler: (@Sendable (Data?) -> Void)? = nil
  ) {
    let providerMessage: ProviderMessage
    do {
      providerMessage = try PropertyListDecoder().decode(ProviderMessage.self, from: message)
    } catch {
      // An app from another version can send messages this build does not know.
      Log.debug("Ignoring app message we cannot decode: \(error)")
      completionHandler?(nil)
      return
    }

    do {
      switch providerMessage {

      case .setInternetResourceEnabled(let enabled):
        let adapter = self.adapter
        Task { @Sendable in
          await adapter?.setInternetResourceEnabled(enabled)
        }
        completionHandler?(nil)

      case .setLogFilter(let logFilter):
        guard let logDir = SharedAccess.connlibLogFolderURL?.path else {
          Log.error("Cannot update log filter: log directory unavailable")
          completionHandler?(nil)
          return
        }

        do {
          try configureLogger(
            logDir: logDir,
            logFilter: logFilter,
            flowLogsDir: SharedAccess.flowLogsFolderURL?.path
          )
        } catch {
          Log.error(error)
        }
        completionHandler?(nil)

      case .setAdditionalHostCandidates(let ips):
        let adapter = self.adapter
        Task { @Sendable in
          await adapter?.setAdditionalHostCandidates(ips)
        }
        completionHandler?(nil)

      case .manualReset:
        let adapter = self.adapter
        Task { @Sendable in
          await adapter?.reset(reason: .requestedByUser)
        }
        completionHandler?(nil)

      case .setForceRelayedConnections(let enabled):
        let adapter = self.adapter
        Task { @Sendable in
          await adapter?.setForceRelayedConnections(enabled)
        }
        completionHandler?(nil)

      case .signOut:
        #if os(iOS)
          do { try Token.delete() } catch { Log.error(error) }
        #endif
        completionHandler?(nil)
      #if os(macOS)
        case .credential(let credential):
          completionHandler?(try PropertyListEncoder().encode(receive(credential)))
      #else
        case .credential:
          completionHandler?(try PropertyListEncoder().encode(CredentialReply.alreadyHasSession))
      #endif
      case .pollUpdates(let request):
        guard let adapter else {
          // The system reports us as connected from the moment `startTunnel` returns, so
          // the app can poll before there is anything to poll. Answer "nothing changed"
          // rather than nothing at all, which the app can only read as a broken tunnel.
          Log.warning("Adapter is nil")
          let empty = StatePollResponse(stateChange: nil, notifications: [])
          completionHandler?(try PropertyListEncoder().encode(empty))
          return
        }

        Task { @Sendable in
          let updates = await adapter.pollUpdates(request)
          completionHandler?(updates)
        }
      case .getStatus:
        let adapter = self.adapter
        #if os(macOS)
          let withoutSession: TunnelStatus = credentialRequest != nil ? .connecting : .disconnected
        #else
          let withoutSession: TunnelStatus = .disconnected
        #endif
        Task { @Sendable in
          // A cycle start never sets `adapter`, and a real start sets it before it
          // reports anything, so its absence means no tunnel rather than a young one,
          // unless the tunnel waits for a credential.
          let status = await adapter?.tunnelStatus() ?? withoutSession
          do {
            completionHandler?(try PropertyListEncoder().encode(status))
          } catch {
            // No answer beats a guessed one: the client reports the failure as such.
            Log.error(error)
            completionHandler?(nil)
          }
        }
      case .getEncodedFirezoneId:
        guard let rawId = defaults.string(forKey: "firezoneId") else {
          Log.error(PacketTunnelProviderError.firezoneIdIsInvalid)
          completionHandler?(nil)
          return
        }
        let encodedId = FirezoneId(uuid: rawId).encoded
        completionHandler?(encodedId.data(using: .utf8))
      case .clearLogs:
        clearLogs(completionHandler)
      case .getLogFolderSize:
        getLogFolderSize(completionHandler)
      case .exportLogs:
        guard let handler = completionHandler else {
          Log.warning("exportLogs requires a completion handler")
          return
        }
        exportLogs(handler)
      case .drainFlowLogs:
        // Ack after the drain: the app stops the tunnel on the response, reaping us.
        Task.detached(priority: .utility) { @Sendable in
          if let spoolDir = SharedAccess.flowLogsFolderURL?.path {
            drainFlowLogs(spoolDir: spoolDir)
          }

          completionHandler?(nil)
        }
      }
    } catch {
      Log.error(error)
      completionHandler?(nil)
    }
  }

  func clearLogs(_ completionHandler: (@Sendable (Data?) -> Void)? = nil) {
    do {
      try Log.clear(in: SharedAccess.logFolderURL)
    } catch {
      Log.error(error)
    }

    completionHandler?(nil)
  }

  func getLogFolderSize(_ completionHandler: (@Sendable (Data?) -> Void)? = nil) {
    guard let logFolderURL = SharedAccess.logFolderURL
    else {
      completionHandler?(nil)

      return
    }

    getLogFolderSizeTask = CancellableTask {
      let size = await Log.size(of: logFolderURL)
      let data = withUnsafeBytes(of: size) { Data($0) }

      // Call completion handler with data if not cancelled
      guard !Task.isCancelled else { return }
      completionHandler?(data)
    }
  }

  func exportLogs(_ completionHandler: @escaping @Sendable (Data?) -> Void) {
    func sendChunk(_ tunnelLogArchive: TunnelLogArchive) {
      do {
        let (chunk, done) = try tunnelLogArchive.readChunk()

        if done {
          self.logExportState = .idle
        }

        completionHandler(chunk)
      } catch {
        Log.error(error)

        completionHandler(nil)
      }
    }

    switch self.logExportState {

    case .inProgress(let tunnelLogArchive):
      sendChunk(tunnelLogArchive)

    case .idle:
      guard let logFolderURL = SharedAccess.logFolderURL
      else {
        completionHandler(nil)

        return
      }

      let tunnelLogArchive = TunnelLogArchive(source: logFolderURL)

      do {
        try tunnelLogArchive.archive()
      } catch {
        Log.error(error)
        completionHandler(nil)

        return
      }

      self.logExportState = .inProgress(tunnelLogArchive)
      sendChunk(tunnelLogArchive)
    }
  }

  func startLogCleanupTask() {
    let maxSizeMb = logCleanupDefaultMaxSizeMb()
    let intervalNs = UInt64(logCleanupDefaultIntervalSecs()) * 1_000_000_000

    // Run cleanup in background task - both immediately and at the default interval
    logCleanupTask = CancellableTask {
      Self.performLogCleanup(maxSizeMb: maxSizeMb)

      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: intervalNs)
        guard !Task.isCancelled else { break }
        Self.performLogCleanup(maxSizeMb: maxSizeMb)
      }
    }
  }

  private static func performLogCleanup(maxSizeMb: UInt32) {
    guard let connlibDir = SharedAccess.connlibLogFolderURL?.path,
      let tunnelDir = SharedAccess.tunnelLogFolderURL?.path
    else {
      Log.warning("Cannot enforce log size cap: log directories unavailable")
      return
    }

    let deletedBytes = enforceLogSizeCap(logDirs: [connlibDir, tunnelDir], maxSizeMb: maxSizeMb)
    if deletedBytes > 0 {
      let deletedMb = deletedBytes / 1024 / 1024
      Log.info("Cleaned up \(deletedMb) MB of old logs")
    }
  }

  // Firezone ID migration. Can be removed once most clients migrate past 1.4.15.
  private func migrateFirezoneId() {
    let filename = "firezone-id"
    let key = "firezoneId"

    // 1. Try to load from file, deleting it
    if let containerURL = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: BundleHelper.appGroupId),
      let idFromFile = try? String(contentsOf: containerURL.appendingPathComponent(filename))
    {
      defaults.set(idFromFile, forKey: key)
      try? FileManager.default.removeItem(at: containerURL.appendingPathComponent(filename))
      return
    }

    // 2. Try to load from dict
    if defaults.string(forKey: key) != nil {
      return
    }

    // 3. Generate and save new one
    defaults.set(FirezoneId.generate().uuid, forKey: key)
  }

  #if os(iOS)
    private static func handleTokenSave(_ token: Token) {
      do { try token.save() } catch { Log.error(error) }
    }
  #endif

  /// Handle commands from the Adapter via channel.
  ///
  /// **Must be called on the main thread.** NEPacketTunnelProvider's properties and methods
  /// have undocumented main-thread requirements:
  /// - `reasserting`: Reading/writing from background threads silently returns stale values
  /// - `cancelTunnelWithError(_:)`: May not properly signal the system from background threads
  /// - `setTunnelNetworkSettings(_:completionHandler:)`: Works from any thread but we keep
  ///   it consistent with other calls
  ///
  /// The caller (`PacketTunnelProviderActorBridge.handle`) dispatches to main before calling.
  fileprivate func handleProviderCommand(_ command: ProviderCommand) {
    switch command {
    case .cancelWithError(let sendableError):
      let error: Error =
        sendableError.requiresSignIn
        ? FirezoneKit.ConnlibError.sessionExpired(sendableError.message)
        : FirezoneKit.ConnlibError.disconnected(sendableError.message)
      cancelTunnelWithError(error)

    case .setReasserting(let value):
      reasserting = value

    case .getReasserting(let responseSender):
      responseSender.send(reasserting)

    case .startLogCleanupTask:
      startLogCleanupTask()

    case .applyNetworkSettings(let payload, let responseSender):
      let neSettings = payload.build()
      setTunnelNetworkSettings(neSettings) { error in
        responseSender.send(error?.localizedDescription)
      }
    }
  }
}

// MARK: - PacketTunnelProviderActorBridge

/// Sendable wrapper for handling provider commands from a concurrent task.
///
/// Marked @unchecked Sendable because PacketTunnelProvider is not Sendable (framework
/// limitation), but the methods called (cancelTunnelWithError, setTunnelNetworkSettings,
/// reasserting) are designed for cross-thread access by NEPacketTunnelProvider.
private final class PacketTunnelProviderActorBridge: @unchecked Sendable {
  private weak var provider: PacketTunnelProvider?

  fileprivate init(_ provider: PacketTunnelProvider) {
    self.provider = provider
  }

  func handle(_ command: ProviderCommand) {
    guard let provider else {
      Log.warning("CommandHandler: provider deallocated, dropping command")
      // Respond to channels to prevent callers from hanging indefinitely
      switch command {
      case .getReasserting(let sender):
        sender.send(false)
      case .applyNetworkSettings(_, let sender):
        sender.send("Provider unavailable")
      case .cancelWithError, .setReasserting, .startLogCleanupTask:
        break  // Fire-and-forget commands, no response needed
      }
      return
    }
    // NEPacketTunnelProvider properties like `reasserting` require main-thread access.
    // Without this, property reads silently fail and channel responses never arrive.
    DispatchQueue.main.async {
      provider.handleProviderCommand(command)
    }
  }

  func cancelTunnel(with error: any Error) {
    guard let provider else { return }

    DispatchQueue.main.async {
      provider.cancelTunnelWithError(error)
    }
  }

  #if os(macOS)
    func credentialTimedOut() {
      guard let provider else { return }

      DispatchQueue.main.async {
        provider.credentialTimedOut()
      }
    }
  #endif
}
