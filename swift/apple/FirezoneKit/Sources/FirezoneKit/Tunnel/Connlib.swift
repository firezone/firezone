//
//  Connlib.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation

/// What the tunnel uses of connlib.
///
/// FirezoneKit is a Swift package and cannot import connlib's UniFFI bindings, so these are its own
/// types. The network extension implements them with the bindings.
public enum Connlib {
  public protocol Bindings: Sendable {
    /// Connects to the portal. Must run in the tunnel's process, whose TUN device it uses.
    func openSession(_ config: Config) throws -> (
      session: any Session, events: any EventStream
    )
  }

  public struct Config: Sendable {
    public let apiURL: String
    public let token: String
    public let deviceId: String
    public let deviceName: String
    public let deviceUuid: String?
    public let deviceSerial: String?
    public let identifierForVendor: String?
    public let isInternetResourceActive: Bool
    public let additionalHostCandidates: [String]
    /// The client certificate to present to the portal.
    public let clientIdentity: X509ClientIdentity?

    public init(
      apiURL: String,
      token: String,
      deviceId: String,
      deviceName: String,
      deviceUuid: String?,
      deviceSerial: String?,
      identifierForVendor: String?,
      isInternetResourceActive: Bool,
      additionalHostCandidates: [String],
      clientIdentity: X509ClientIdentity?
    ) {
      self.apiURL = apiURL
      self.token = token
      self.deviceId = deviceId
      self.deviceName = deviceName
      self.deviceUuid = deviceUuid
      self.deviceSerial = deviceSerial
      self.identifierForVendor = identifierForVendor
      self.isInternetResourceActive = isInternetResourceActive
      self.additionalHostCandidates = additionalHostCandidates
      self.clientIdentity = clientIdentity
    }
  }

  /// A running session. Dropping the last reference to it shuts connlib down and ends its
  /// event stream.
  public protocol Session: AnyObject, Sendable {
    func disconnect()
    func setInternetResourceState(active: Bool)
    func setAdditionalHostCandidates(ips: [String])
    func setDns(dnsServers: [String])
    func reset(reason: ResetReason)
    func setForceRelayedConnections(enabled: Bool)
  }

  public protocol EventStream: AnyObject, Sendable {
    /// The next event, or `nil` once the session is gone. Cancelling the task does not end the wait.
    func nextEvent() async -> Event?
  }

  public enum ResetReason: Sendable {
    case networkChanged
    case requestedByUser
  }

  public enum Event: Sendable {
    case tunInterfaceUpdated(
      ipv4: String, ipv6: String, dns: [String], searchDomain: String?,
      ipv4Routes: [NetworkSettings.Cidr], ipv6Routes: [NetworkSettings.Cidr])
    case resourcesUpdated([Resource])
    case connectedToPortal(accountSlug: String, actorName: String, sessionExpiresAt: Date)
    case allGatewaysOffline(resourceId: String)
    case gatewayVersionMismatch(resourceId: String)
    case disconnected(userMessage: String, logMessage: String, requiresSignIn: Bool)
  }
}
