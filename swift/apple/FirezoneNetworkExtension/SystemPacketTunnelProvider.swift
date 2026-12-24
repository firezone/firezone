//
//  SystemPacketTunnelProvider.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import FirezoneKit
import NetworkExtension

/// Sets up the process and passes the system's calls on to `Tunnel`.
class SystemPacketTunnelProvider: NEPacketTunnelProvider {
  private let tunnel: Tunnel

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

    // swiftlint:disable:next no_userdefaults_standard - NetworkExtension DI entry point uses shared UserDefaults store
    let defaults = UserDefaults.standard
    let connlib = UniFFIBindings()
    #if os(macOS)
      tunnel = Tunnel(
        connlib: connlib, defaults: defaults, tokenResolver: tokenResolver)
    #else
      tunnel = Tunnel(connlib: connlib, defaults: defaults)
    #endif

    super.init()

    // Log version information immediately on startup
    let bundleId = Bundle.main.bundleIdentifier ?? "unknown"
    Log.info(
      "NetworkExtension starting - Version: \(BundleHelper.version), Build: \(BundleHelper.buildNumber), Bundle ID: \(bundleId)"
    )
  }

  deinit {
    stopTelemetry()
  }

  override func startTunnel(
    // swiftlint:disable:next discouraged_optional_collection - Apple API signature
    options: [String: NSObject]?,
    completionHandler: @escaping @Sendable (Error?) -> Void
  ) {
    tunnel.start(on: self, options: options, completionHandler: completionHandler)
  }

  // Overridden only to log: the system's sleep and wake callbacks are otherwise silent.
  override func sleep(completionHandler: @escaping @Sendable () -> Void) {
    Log.log("sleep")

    completionHandler()
  }

  override func wake() {
    Log.log("wake")
  }

  override func stopTunnel(
    with reason: NEProviderStopReason, completionHandler: @escaping @Sendable () -> Void
  ) {
    tunnel.stop(reason: reason, completionHandler: completionHandler)
  }

  override func handleAppMessage(
    _ message: Data, completionHandler: (@Sendable (Data?) -> Void)? = nil
  ) {
    tunnel.handleMessage(message, completionHandler: completionHandler)
  }
}
