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

  private let messages = ProviderMessages()
  private var logCleanupTask: CancellableTask?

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

    // Extract token from options before any async work
    let passedToken = options?["token"] as? String

    // The profile's own identity reference, the fallback when the app pinned none.
    let profileIdentityReference =
      (protocolConfiguration as? NETunnelProviderProtocol)?.identityReference

    // Keychain access is thread-safe, so the token loads synchronously. Every
    // session requires one, including starts initiated by the system or an older app.
    guard var token = loadToken(passedToken: passedToken) else {
      completionHandler(PacketTunnelProviderError.credentialNotConfigured)
      return
    }

    let identityReference =
      options?["identityReference"] as? Data ?? profileIdentityReference

    Log.info(
      "VPN client certificate "
        + (identityReference.map { "will be presented (\($0.count) bytes)" }
          ?? "will not be presented"))

    // Save new tokens and legacy tokens without settings only after the portal accepts them.
    let needsTokenSave = passedToken != nil || token.signInSettings == nil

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

    let signInSettings: SignInSettings
    do {
      if let savedSettings = token.signInSettings {
        signInSettings = savedSettings
      } else if passedToken != nil, let data = options?["signInSettings"] as? Data {
        signInSettings = try PropertyListDecoder().decode(SignInSettings.self, from: data)
      } else {
        signInSettings = SignInSettings(
          accountSlug: providerConfiguration.withMDMOverride(forKey: Configuration.Keys.accountSlug)
            ?? ConfigurationDefaults.accountSlug,
          authURL: providerConfiguration[Configuration.Keys.authURL]
            ?? ConfigurationDefaults.authURL,
          apiURL: providerConfiguration.withMDMOverride(forKey: Configuration.Keys.apiURL)
            ?? ConfigurationDefaults.apiURL
        )
      }
    } catch {
      Log.error(error)
      completionHandler(PacketTunnelProviderError.providerConfigurationIsInvalid)
      return
    }
    let profileIsManaged =
      (protocolConfiguration as? NETunnelProviderProtocol)?.isManagedProfile ?? false
    if signInSettings.differsFromManaged(
      in: providerConfiguration, profileIsManaged: profileIsManaged)
    {
      Log.info("Sign-in settings differ from the managed settings, signing out")
      do { try Token.delete() } catch { Log.error(error) }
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
      providerCommandSender: commandSender
    )

    // Store adapter reference so it's accessible to stopTunnel()
    self.adapter = adapter
    #if os(macOS)
      ActiveTunnel.attach(adapter)
    #endif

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
        if needsTokenSave { PacketTunnelProvider.handleTokenSave(token) }
        completionHandler(nil)
      } catch {
        #if os(macOS)
          ActiveTunnel.detach(adapter)
        #endif
        Log.error(error)
        completionHandler(error)
      }
    }
  }

  /// Loads the token from passed value or Keychain.
  private func loadToken(passedToken: String?) -> Token? {
    if let token = Token(passedToken) { return token }

    do { return try Token.load() } catch { Log.error(error) }
    return nil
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

    // Cancel command consumer - CancellableTask handles cancellation on deinit
    commandConsumerTask = nil

    // handles both connlib-initiated and user-initiated stops
    let adapter = self.adapter
    #if os(macOS)
      if let adapter { ActiveTunnel.detach(adapter) }
    #endif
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

  // iOS and macOS apps from before the XPC transition use the VPN framework.
  override func handleAppMessage(
    _ message: Data, completionHandler: (@Sendable (Data?) -> Void)? = nil
  ) {
    messages.handle(message, adapter: adapter) { completionHandler?($0) }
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

  #if os(macOS)
    private static func handleTokenSave(_ token: Token) {
      do {
        try token.save()
      } catch let error as KeychainError {
        // macOS 13 and below have a bug that raises an error when a root proc (such as our system extension) tries
        // to add an item to the system keychain. We can safely ignore this.
        if #unavailable(macOS 14.0), case .appleSecError("SecItemAdd", 100001) = error {
          // ignore
        } else {
          Log.error(error)
        }
      } catch {
        Log.error(error)
      }
    }
  #endif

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
}
