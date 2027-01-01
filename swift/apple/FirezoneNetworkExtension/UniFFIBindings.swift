//
//  UniFFIBindings.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import FirezoneKit
import Foundation

/// connlib through its UniFFI bindings.
struct UniFFIBindings: Connlib.Bindings {
  func openSession(_ config: Connlib.Config) throws -> (
    session: any Connlib.Session, events: any Connlib.EventStream
  ) {
    if let identity = config.clientIdentity { logClientCertificate(identity) }

    let connection = try connectApple(
      apiUrl: config.apiURL,
      token: config.token,
      deviceId: config.deviceId,
      deviceName: config.deviceName,
      deviceInfo: DeviceInfo(
        firebaseInstallationId: nil,
        deviceUuid: config.deviceUuid,
        deviceSerial: config.deviceSerial,
        identifierForVendor: config.identifierForVendor
      ),
      isInternetResourceActive: config.isInternetResourceActive,
      additionalHostCandidates: config.additionalHostCandidates,
      // The portal accepts every client certificate at the TLS layer and judges it at the
      // application layer, so whether this one is acceptable is not ours to decide.
      tlsIdentity: config.clientIdentity.map { AppleClientTlsIdentity($0) }
    )

    return (session: connection.session, events: connection.events)
  }

  func configureLogging(logDir: String, logFilter: String, flowLogsDir: String?) throws {
    try configureLogger(logDir: logDir, logFilter: logFilter, flowLogsDir: flowLogsDir)
  }

  var isStreamingLogs: Bool { isLogStreamingActive() }

  var logCleanupInterval: Duration { .seconds(logCleanupDefaultIntervalSecs()) }

  func enforceLogSizeLimit(in logDirs: [String]) -> UInt64 {
    enforceLogSizeCap(logDirs: logDirs, maxSizeMb: logCleanupDefaultMaxSizeMb())
  }

  func uploadFlowLogs(in spoolDir: String) {
    drainFlowLogs(spoolDir: spoolDir)
  }

  func hash(deviceId: String) -> String {
    hashDeviceId(id: deviceId)
  }

  private func logClientCertificate(_ identity: X509ClientIdentity) {
    guard
      let parsed = identity.certificateChain.first.flatMap({ parseClientCertificate(der: $0) })
    else {
      Log.warning("Presenting a client certificate we could not parse")
      return
    }

    Log.info(
      "Client certificate "
        + "(fingerprint=\(parsed.fingerprint), valid=\(parsed.isCurrentlyValid), "
        + "notAfter=\(parsed.notAfter), clientAuthEku=\(parsed.hasClientAuthEku), "
        + "mdmDeviceId=\(Self.describe(parsed.mdmDeviceId)), schemes=\(identity.signatureSchemes))"
    )
  }

  private static func describe(_ claim: Claim) -> String {
    let value = claim.value ?? "none"

    guard let error = claim.error else { return value }

    return "\(value) (unusable: \(error))"
  }
}

extension Session: Connlib.Session {
  public func reset(reason: Connlib.ResetReason) {
    switch reason {
    case .networkChanged: reset(reason: ResetReason.networkChanged)
    case .requestedByUser: reset(reason: ResetReason.requestedByUser)
    }
  }
}

extension EventStream: Connlib.EventStream {
  public func nextEvent() async -> Connlib.Event? {
    await next().map { Connlib.Event($0) }
  }
}

/// Presents the keychain-held VPN identity to connlib's TLS stack.
private final class AppleClientTlsIdentity: ClientTlsIdentity, @unchecked Sendable {
  private let identity: X509ClientIdentity

  init(_ identity: X509ClientIdentity) {
    self.identity = identity
  }

  func certificateChain() throws -> [Data] {
    identity.certificateChain
  }

  func supportedSignatureSchemes() throws -> [TlsSignatureScheme] {
    identity.signatureSchemes.map { $0.tlsSignatureScheme }
  }

  func sign(scheme: TlsSignatureScheme, message: Data) throws -> Data {
    try identity.sign(scheme: X509SignatureScheme(scheme), message: message)
  }
}

extension X509SignatureScheme {
  fileprivate init(_ scheme: TlsSignatureScheme) {
    switch scheme {
    case .rsaPkcs1Sha256: self = .rsaPkcs1Sha256
    case .rsaPkcs1Sha384: self = .rsaPkcs1Sha384
    case .rsaPkcs1Sha512: self = .rsaPkcs1Sha512
    case .rsaPssSha256: self = .rsaPssSha256
    case .rsaPssSha384: self = .rsaPssSha384
    case .rsaPssSha512: self = .rsaPssSha512
    case .ecdsaNistp256Sha256: self = .ecdsaNistp256Sha256
    case .ecdsaNistp384Sha384: self = .ecdsaNistp384Sha384
    case .ecdsaNistp521Sha512: self = .ecdsaNistp521Sha512
    }
  }

  fileprivate var tlsSignatureScheme: TlsSignatureScheme {
    switch self {
    case .rsaPkcs1Sha256: return .rsaPkcs1Sha256
    case .rsaPkcs1Sha384: return .rsaPkcs1Sha384
    case .rsaPkcs1Sha512: return .rsaPkcs1Sha512
    case .rsaPssSha256: return .rsaPssSha256
    case .rsaPssSha384: return .rsaPssSha384
    case .rsaPssSha512: return .rsaPssSha512
    case .ecdsaNistp256Sha256: return .ecdsaNistp256Sha256
    case .ecdsaNistp384Sha384: return .ecdsaNistp384Sha384
    case .ecdsaNistp521Sha512: return .ecdsaNistp521Sha512
    }
  }
}

// MARK: - UniFFI → FirezoneKit type conversions

extension Connlib.Event {
  fileprivate init(_ event: Event) {
    switch event {
    case .tunInterfaceUpdated(
      let ipv4, let ipv6, let dns, let searchDomain, let ipv4Routes, let ipv6Routes):
      self = .tunInterfaceUpdated(
        ipv4: ipv4, ipv6: ipv6, dns: dns, searchDomain: searchDomain,
        ipv4Routes: ipv4Routes.map { .init(address: $0.address, prefix: Int($0.prefix)) },
        ipv6Routes: ipv6Routes.map { .init(address: $0.address, prefix: Int($0.prefix)) })
    case .resourcesUpdated(let resources):
      self = .resourcesUpdated(resources.map { .init($0) })
    case .connectedToPortal(let accountSlug, let actorName, let sessionExpiresAt):
      self = .connectedToPortal(
        accountSlug: accountSlug, actorName: actorName, sessionExpiresAt: sessionExpiresAt)
    case .allGatewaysOffline(let resourceId):
      self = .allGatewaysOffline(resourceId: resourceId)
    case .gatewayVersionMismatch(let resourceId):
      self = .gatewayVersionMismatch(resourceId: resourceId)
    case .disconnected(let error):
      self = .disconnected(
        userMessage: error.userMessage(), logMessage: error.logMessage(),
        requiresSignIn: error.requiresSignIn())
    }
  }
}

extension FirezoneKit.Resource {
  fileprivate init(_ resource: Resource) {
    switch resource {
    case .dns(let resource):
      self.init(
        id: resource.id, name: resource.name, address: resource.address,
        addressDescription: resource.addressDescription,
        status: .init(resource.status), sites: resource.sites.map { .init($0) }, type: .dns)
    case .cidr(let resource):
      self.init(
        id: resource.id, name: resource.name, address: resource.address,
        addressDescription: resource.addressDescription,
        status: .init(resource.status), sites: resource.sites.map { .init($0) }, type: .cidr)
    case .internet(let resource):
      self.init(
        id: resource.id, name: resource.name, address: nil, addressDescription: nil,
        status: .init(resource.status), sites: resource.sites.map { .init($0) }, type: .internet)
    case .devicePool(let resource):
      self.init(
        id: resource.id, name: resource.name, address: nil, addressDescription: nil,
        status: .unknown, sites: [], type: .devicePool,
        devices: resource.devices.map { .init($0) })
    }
  }
}

extension FirezoneKit.Site {
  init(_ site: Site) {
    self.init(id: site.id, name: site.name)
  }
}

extension FirezoneKit.ConnectedDevice {
  init(_ device: ConnectedDevice) {
    self.init(
      id: device.id,
      name: device.name,
      slug: device.slug,
      tunIPv4: device.tunIpv4,
      tunIPv6: device.tunIpv6
    )
  }
}

extension FirezoneKit.ResourceStatus {
  init(_ status: ResourceStatus) {
    switch status {
    case .unknown: self = .unknown
    case .online: self = .online
    case .offline: self = .offline
    }
  }
}
