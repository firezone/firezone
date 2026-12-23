//
//  FakeTunnelManager.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  @preconcurrency import NetworkExtension

  @testable import FirezoneKit

  /// Edits the VPN profile of `session`, which keeps the saved one. As in `FakeTunnelSession`,
  /// the names in brackets are sections of the log that shows what macOS does.
  @MainActor
  final class FakeTunnelManager: TunnelProviderManager {
    /// A new profile is enabled before it is even saved (`profile`). Unproven: the first save
    /// keeps it enabled.
    var isEnabled = true
    var localizedDescription: String?
    var protocolConfiguration: NEVPNProtocol?
    var tunnelSession: (any TunnelProviderSession)? { session }
    let extensionBundleIdentifier = "dev.firezone.firezone.network-extension"

    private let session: FakeTunnelSession

    init(session: FakeTunnelSession) {
      self.session = session
    }

    func saveToPreferences() async throws {
      guard let profile = protocolConfiguration?.copy() as? NETunnelProviderProtocol else {
        throw NEVPNError(.configurationInvalid)
      }
      session.saveProfile(profile, isEnabled: isEnabled)
    }

    /// Discards what was not saved (`profile`).
    func loadFromPreferences() async throws {
      isEnabled = session.isEnabled
      protocolConfiguration = session.profile?.copy() as? NETunnelProviderProtocol
    }
  }

  @MainActor
  struct FakeTunnelManagerFactory: TunnelProviderManagerFactory {
    let session: FakeTunnelSession

    func loadAllFromPreferences() async throws -> [any TunnelProviderManager] {
      guard session.profile != nil else { return [] }

      let manager = FakeTunnelManager(session: session)
      try await manager.loadFromPreferences()
      return [manager]
    }

    func createManager() -> any TunnelProviderManager { FakeTunnelManager(session: session) }
  }
#endif
