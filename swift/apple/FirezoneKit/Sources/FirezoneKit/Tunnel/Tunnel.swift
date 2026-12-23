//
//  Tunnel.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
import NetworkExtension

/// What `Tunnel` needs from the `NEPacketTunnelProvider` it runs in.
///
/// The members mirror Apple's API exactly, which lets the class conform without a wrapper.
/// Tests need the protocol: outside a network extension, `NEPacketTunnelProvider()` is `nil`
/// despite its type, so they can't create a subclass either.
public protocol PacketTunnelProvider: AnyObject {
  var protocolConfiguration: NEVPNProtocol { get }
  var reasserting: Bool { get set }
  func setTunnelNetworkSettings(
    _ tunnelNetworkSettings: NETunnelNetworkSettings?,
    completionHandler: (@Sendable ((any Error)?) -> Void)?)
  func cancelTunnelWithError(_ error: (any Error)?)
}

extension NEPacketTunnelProvider: PacketTunnelProvider {}

/// Runs the tunnel on behalf of the network extension's `NEPacketTunnelProvider`.
public final class Tunnel {
  /// Set when the tunnel starts. Weak because the provider owns this object.
  private weak var provider: (any PacketTunnelProvider)?

  private var adapter: Adapter?
  /// Where the token of the running session came from.
  private var tokenSource: TokenSource?
  #if os(macOS)
    private var logoutObserver: AnyObject?
    /// Set while a start waits for its token.
    private var tokenTask: CancellableTask?
  #endif
  /// Task for consuming commands from Adapter. Uses CancellableTask for RAII cleanup.
  private var commandConsumerTask: CancellableTask?

  enum LogExportState {
    case inProgress(TunnelLogArchive)
    case idle
  }

  private var getLogFolderSizeTask: CancellableTask?
  private var logCleanupTask: CancellableTask?

  private var logExportState: LogExportState = .idle
  private let defaults: UserDefaults
  private let connlib: any Connlib.Bindings

  #if os(macOS)
    /// Calls back once the user has logged out, for as long as its result is kept. `nil` if it
    /// can't tell.
    public typealias ObserveLogout = (uid_t, _ onLogout: @escaping () -> Void) -> AnyObject?

    private let tokenResolver: TokenResolver
    private let observeLogout: ObserveLogout

    public init(
      connlib: any Connlib.Bindings, defaults: UserDefaults,
      tokenResolver: TokenResolver,
      observeLogout: @escaping ObserveLogout = LogoutObserver.init(userID:onLogout:)
    ) {
      self.connlib = connlib
      self.defaults = defaults
      self.tokenResolver = tokenResolver
      self.observeLogout = observeLogout
      migrateFirezoneId()
    }
  #else
    public init(
      connlib: any Connlib.Bindings, defaults: UserDefaults
    ) {
      self.connlib = connlib
      self.defaults = defaults
      migrateFirezoneId()
    }
  #endif

  public func start(
    on provider: any PacketTunnelProvider,
    // swiftlint:disable:next discouraged_optional_collection - Apple API signature
    options: [String: NSObject]?,
    completionHandler: @escaping @Sendable (Error?) -> Void
  ) {
    self.provider = provider

    // Dummy start to attach a utun for cleanup later
    if options?["cycleStart"] as? Bool == true {
      Log.info("Cycle start requested - extension awakened and temporarily starting tunnel")
      completionHandler(nil)
      return
    }

    // Log version on actual tunnel start
    Log.info(
      "Starting tunnel - Version: \(BundleHelper.version), Build: \(BundleHelper.buildNumber)")

    // The profile's own identity reference, the fallback when the app pinned none.
    let profileIdentityReference =
      (provider.protocolConfiguration as? NETunnelProviderProtocol)?.identityReference

    let identityReference =
      options?["identityReference"] as? Data ?? profileIdentityReference

    #if os(macOS)
      let bridge = TunnelBridge(self)
      tokenTask = CancellableTask { @Sendable [tokenResolver] in
        let resolved = await tokenResolver.resolve()
        await bridge.start(
          with: resolved, identityReference: identityReference, completionHandler: completionHandler
        )
      }
    #else
      start(
        with: loadToken(), identityReference: identityReference,
        completionHandler: completionHandler)
    #endif
  }

  fileprivate func start(
    with resolved: (Token, TokenSource)?,
    identityReference: Data?,
    completionHandler: @escaping @Sendable (Error?) -> Void
  ) {
    #if os(macOS)
      tokenTask = nil
    #endif

    // Every session requires a token, including starts initiated by the system or an older app.
    guard case (var token, let source)? = resolved else {
      completionHandler(PacketTunnelProviderError.credentialNotConfigured)
      return
    }
    tokenSource = source

    Log.info(
      "VPN client certificate "
        + (identityReference.map { "will be presented (\($0.count) bytes)" }
          ?? "will not be presented"))

    // On iOS, the token of older versions and tokens without settings are saved only after
    // the portal accepts them. On macOS, the user's token always carries its settings and the
    // machine token is only read.
    #if os(iOS)
      let needsTokenSave = source == .legacy || token.signInSettings == nil
    #endif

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
      (provider?.protocolConfiguration as? NETunnelProviderProtocol)?.isManagedProfile ?? false
    if signInSettings.differsFromManaged(
      in: providerConfiguration, profileIsManaged: profileIsManaged)
    {
      Log.info("Sign-in settings differ from the managed settings, signing out")
      deleteToken(from: source, rejected: false)
      completionHandler(PacketTunnelProviderError.credentialNotConfigured)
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
      connlib: connlib,
      providerCommandSender: commandSender
    )

    // Store adapter reference so it's accessible to stopTunnel()
    self.adapter = adapter

    // Start command consumer loop
    let handler = TunnelBridge(self)
    commandConsumerTask = CancellableTask { @Sendable in
      for await command in commandReceiver.stream {
        handler.handle(command)
      }
      Log.log("Provider command consumer finished")
    }

    #if os(macOS)
      logoutObserver = nil
      if case .user(let userID) = source { stopOnLogout(of: userID) }
    #endif

    // Start the adapter asynchronously. The Task only captures Sendable values:
    // - adapter: actor (Sendable)
    // - completionHandler: @Sendable
    // - token: Token (Sendable)
    Task { @Sendable [token] in
      do {
        try await adapter.start()
        #if os(iOS)
          if needsTokenSave { Tunnel.handleTokenSave(token) }
        #endif
        completionHandler(nil)
      } catch {
        Log.error(error)
        completionHandler(error)
      }
    }
  }

  #if os(macOS)
    fileprivate typealias TokenSource = TokenResolver.Source

    private var usesMachineToken: Bool { tokenSource == .machine }

    private func deleteToken(from source: TokenSource, rejected: Bool) {
      tokenResolver.delete(from: source, rejected: rejected)
    }

    /// Ends the user's access to Resources with their login session.
    private func stopOnLogout(of userID: uid_t) {
      let bridge = TunnelBridge(self)
      logoutObserver = observeLogout(userID) { [weak self] in
        Log.info("uid \(userID) logged out, stopping their tunnel")
        // Cancelling the tunnel ourselves doesn't make the system call `stopTunnel`.
        self?.stop(reason: .userLogout) { bridge.cancelTunnel() }
      }
      if logoutObserver == nil {
        Log.info("Can't tell when uid \(userID) logs out, their tunnel will stay up")
      }
    }
  #endif

  #if os(iOS)
    fileprivate typealias TokenSource = Token.Location

    private var usesMachineToken: Bool { false }

    private func loadToken() -> (Token, TokenSource)? {
      do {
        if let token = try Token.load(from: .user) { return (token, .user) }
        return try Token.load(from: .legacy).map { ($0, .legacy) }
      } catch {
        Log.warning("No token for the signed-in user: \(error)")
        return nil
      }
    }

    /// Deletes the token the tunnel started with.
    private func deleteToken(from source: TokenSource, rejected _: Bool) {
      do { try Token.delete(from: source) } catch { Log.error(error) }
    }

    /// Saves the token as the signed-in user's, who from then on owns the item of older
    /// versions.
    private static func handleTokenSave(_ token: Token) {
      do {
        try token.save(to: .user)
        try Token.delete(from: .legacy)
      } catch {
        Log.error(error)
      }
    }
  #endif

  private func loadProviderConfiguration() throws -> [String: String] {
    guard let protocolConfiguration = provider?.protocolConfiguration as? NETunnelProviderProtocol
    else { throw PacketTunnelProviderError.providerConfigurationIsInvalid }

    guard let raw = protocolConfiguration.providerConfiguration else { return [:] }
    guard let typed = raw as? [String: String] else {
      throw PacketTunnelProviderError.providerConfigurationIsInvalid
    }
    return typed
  }

  // This can be called by the system, or initiated by connlib.
  // When called by the system, we call Adapter.stop() from here.
  // When initiated by connlib, we've already called stop() there.
  public func stop(
    reason: NEProviderStopReason, completionHandler: @escaping @Sendable () -> Void
  ) {
    Log.log("stopTunnel: Reason: \(Self.describe(reason))")

    logCleanupTask = nil
    #if os(macOS)
      tokenTask = nil
      logoutObserver = nil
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
  public func handleMessage(
    _ message: Data, completionHandler: (@Sendable (Data?) -> Void)?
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
          try connlib.configureLogging(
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
        // The app deletes the user's token itself. On iOS, this removes the item of older
        // versions; the macOS machine token stays.
        #if os(iOS)
          do { try Token.delete(from: .legacy) } catch { Log.error(error) }
        #endif
        completionHandler?(nil)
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

        let usesMachineToken = self.usesMachineToken
        Task { @Sendable in
          let updates = await adapter.pollUpdates(request, usesMachineToken: usesMachineToken)
          completionHandler?(updates)
        }
      case .getStatus:
        let adapter = self.adapter
        #if os(macOS)
          let isWaitingForToken = tokenTask != nil
        #else
          let isWaitingForToken = false
        #endif
        Task { @Sendable in
          // A cycle start never sets `adapter`, and a real start sets it once it has a
          // token, so without either there is no tunnel rather than a young one.
          let status =
            await adapter?.tunnelStatus() ?? (isWaitingForToken ? .connecting : .disconnected)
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
        let encodedId = FirezoneId(uuid: rawId).encoded(by: connlib)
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
        Task.detached(priority: .utility) { @Sendable [connlib] in
          if let spoolDir = SharedAccess.flowLogsFolderURL?.path {
            connlib.uploadFlowLogs(in: spoolDir)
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
    // Run cleanup in background task - both immediately and at the default interval
    logCleanupTask = CancellableTask { [connlib] in
      Self.performLogCleanup(connlib)

      while !Task.isCancelled {
        try? await Task.sleep(for: connlib.logCleanupInterval)
        guard !Task.isCancelled else { break }
        Self.performLogCleanup(connlib)
      }
    }
  }

  private static func performLogCleanup(_ connlib: any Connlib.Bindings) {
    guard let connlibDir = SharedAccess.connlibLogFolderURL?.path,
      let tunnelDir = SharedAccess.tunnelLogFolderURL?.path
    else {
      Log.warning("Cannot enforce log size cap: log directories unavailable")
      return
    }

    let deletedBytes = connlib.enforceLogSizeLimit(in: [connlibDir, tunnelDir])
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
    if let containerURL = SharedAccess.baseFolderURL,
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

  #if os(macOS)
    /// **Must be called on the main thread**, see `handleProviderCommand`.
    fileprivate func cancelTunnel() { provider?.cancelTunnelWithError(nil) }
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
  /// The caller (`TunnelBridge.handle`) dispatches to main before calling.
  fileprivate func handleProviderCommand(_ command: ProviderCommand) {
    switch command {
    case .cancelWithError(let sendableError):
      if sendableError.requiresSignIn, let tokenSource {
        deleteToken(from: tokenSource, rejected: true)
      }
      let error: Error =
        sendableError.requiresSignIn
        ? Connlib.Error.sessionExpired(sendableError.message)
        : Connlib.Error.disconnected(sendableError.message)
      provider?.cancelTunnelWithError(error)

    case .setReasserting(let value):
      provider?.reasserting = value

    case .getReasserting(let responseSender):
      responseSender.send(provider?.reasserting ?? false)

    case .startLogCleanupTask:
      startLogCleanupTask()

    case .applyNetworkSettings(let payload, let responseSender):
      guard let provider else {
        responseSender.send("Provider unavailable")
        return
      }
      let neSettings = payload.build()
      provider.setTunnelNetworkSettings(neSettings) { error in
        responseSender.send(error?.localizedDescription)
      }
    }
  }
}

/// Sendable wrapper for reaching the `Tunnel` from a concurrent task.
///
/// Marked @unchecked Sendable because Tunnel is not Sendable, but it is only
/// accessed on the main thread here.
private final class TunnelBridge: @unchecked Sendable {
  private weak var tunnel: Tunnel?

  init(_ tunnel: Tunnel) {
    self.tunnel = tunnel
  }

  #if os(macOS)
    /// Continues a start that waited for its token, unless the tunnel was stopped meanwhile.
    @MainActor
    func start(
      with resolved: (Token, TokenResolver.Source)?,
      identityReference: Data?,
      completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
      guard !Task.isCancelled, let tunnel else {
        completionHandler(PacketTunnelProviderError.credentialNotConfigured)
        return
      }
      tunnel.start(
        with: resolved, identityReference: identityReference, completionHandler: completionHandler)
    }

    func cancelTunnel() {
      DispatchQueue.main.async { self.tunnel?.cancelTunnel() }
    }
  #endif

  func handle(_ command: ProviderCommand) {
    // NEPacketTunnelProvider properties like `reasserting` require main-thread access.
    // Without this, property reads silently fail and channel responses never arrive.
    DispatchQueue.main.async {
      guard let tunnel = self.tunnel else {
        Log.warning("CommandHandler: tunnel deallocated, dropping command")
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
      tunnel.handleProviderCommand(command)
    }
  }
}
