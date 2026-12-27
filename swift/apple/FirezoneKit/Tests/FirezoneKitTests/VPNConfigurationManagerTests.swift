//
//  VPNConfigurationManagerTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
import NetworkExtension
import Testing

@testable import FirezoneKit

@MainActor
private func makeManager(
  providerBundleIdentifier: String? = MockTunnelProviderManager.extensionBundleIdentifier,
  identityReference: Data? = nil
) -> MockTunnelProviderManager {
  let configuration = NETunnelProviderProtocol()
  configuration.providerBundleIdentifier = providerBundleIdentifier
  configuration.identityReference = identityReference
  configuration.providerConfiguration = ["accountSlug": "example-corp"]
  configuration.serverAddress = "Firezone"
  return MockTunnelProviderManager(protocolConfiguration: configuration)
}

@Suite("VPNConfigurationManager Tests")
struct VPNConfigurationManagerTests {
  @Test("An app-created configuration is not managed")
  @MainActor
  func appCreatedConfigurationIsNotManaged() async throws {
    let factory = MockTunnelProviderManagerFactory(manager: makeManager())

    let manager = try #require(
      await VPNConfigurationManager.load(using: factory))

    #expect(!manager.isManaged)
    #expect(try manager.identityReference() == nil)
  }

  @Test("A configuration carrying a client certificate is managed")
  @MainActor
  func certificateConfigurationIsManaged() async throws {
    let reference = Data([1, 2, 3])
    let factory = MockTunnelProviderManagerFactory(
      manager: makeManager(identityReference: reference))

    let manager = try #require(
      await VPNConfigurationManager.load(using: factory))

    #expect(manager.isManaged)
    #expect(try manager.identityReference() == reference)
  }

  @Test("A profile without a provider bundle identifier is managed and repaired")
  @MainActor
  func profileWithoutProviderBundleIdentifierIsManaged() async throws {
    let tunnelManager = makeManager(providerBundleIdentifier: nil)
    let factory = MockTunnelProviderManagerFactory(manager: tunnelManager)

    let manager = try #require(
      await VPNConfigurationManager.load(using: factory))

    #expect(manager.isManaged)
    #expect(tunnelManager.saveCount == 1)
    #expect(
      (tunnelManager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
        == MockTunnelProviderManager.extensionBundleIdentifier)
  }

  @Test("A repaired profile stays managed on the next load")
  @MainActor
  func repairedProfileStaysManaged() async throws {
    let tunnelManager = makeManager(providerBundleIdentifier: nil)
    let factory = MockTunnelProviderManagerFactory(manager: tunnelManager)
    _ = try await VPNConfigurationManager.load(using: factory)

    let reloaded = try #require(await VPNConfigurationManager.load(using: factory))

    #expect(reloaded.isManaged)
    #expect(tunnelManager.saveCount == 1)
    #expect(
      (tunnelManager.protocolConfiguration as? NETunnelProviderProtocol)?.isManagedProfile == true)
  }

  @Test("Configurations for another extension are ignored")
  @MainActor
  func otherExtensionsAreIgnored() async throws {
    let factory = MockTunnelProviderManagerFactory(
      manager: makeManager(providerBundleIdentifier: "com.example.vpn.extension"))

    let manager = try await VPNConfigurationManager.load(using: factory)

    #expect(manager == nil)
  }

  @Test("The configuration with a client certificate wins")
  @MainActor
  func certificateConfigurationIsPreferred() async throws {
    let reference = Data([4, 5, 6])
    let factory = MockTunnelProviderManagerFactory(
      manager: makeManager(),
      otherManagers: [makeManager(identityReference: reference)])

    let manager = try #require(
      await VPNConfigurationManager.load(using: factory))

    #expect(try manager.identityReference() == reference)
  }

  @Test("Settings are not written back to a managed profile")
  @MainActor
  func managedProfileIsNotWrittenTo() async throws {
    let tunnelManager = makeManager(identityReference: Data([7]))
    let factory = MockTunnelProviderManagerFactory(manager: tunnelManager)

    let manager = try #require(
      await VPNConfigurationManager.load(using: factory))

    try await manager.save(providerConfiguration: ["accountSlug": "other"])

    #expect(tunnelManager.saveCount == 0)
    #expect(
      (tunnelManager.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        as? [String: String] == ["accountSlug": "example-corp"])
  }

  @Test("A managed profile makes settings read-only")
  @MainActor
  func managedProfileForcesSettings() async throws {
    let defaults = UserDefaults.makeTestDefaults()
    let configuration = Configuration(userDefaults: defaults)
    let factory = MockTunnelProviderManagerFactory(
      manager: makeManager(identityReference: Data([8])))

    let manager = try #require(
      await VPNConfigurationManager.load(using: factory))
    try await manager.loadConfiguration(into: configuration, userDefaults: defaults)

    #expect(configuration.isVPNConfigurationManaged)
    #expect(configuration.isApiURLForced)
    #expect(configuration.isAccountSlugForced)
    #expect(configuration.accountSlug == "example-corp")
  }
}
