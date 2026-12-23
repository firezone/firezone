@preconcurrency import NetworkExtension

open class TunnelProvider: NEPacketTunnelProvider {
  public let dependency: String
  public private(set) var stopReason: NEProviderStopReason?

  public init(dependency: String) {
    self.dependency = dependency
    super.init()
  }

  /// Only declared so that a subclass can override what macOS calls.
  override public init() { fatalError("subclasses pass their dependencies") }

  override open func startTunnel(
    options: [String: NSObject]?, completionHandler: @escaping @Sendable ((any Error)?) -> Void
  ) {
    guard let profile = protocolConfiguration as? NETunnelProviderProtocol else {
      return completionHandler(CocoaError(.featureUnsupported))
    }
    let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: profile.serverAddress ?? "?")
    setTunnelNetworkSettings(settings) { completionHandler($0) }
  }

  override open func stopTunnel(
    with reason: NEProviderStopReason, completionHandler: @escaping @Sendable () -> Void
  ) {
    stopReason = reason
    completionHandler()
  }

  override open func handleAppMessage(
    _ messageData: Data, completionHandler: (@Sendable (Data?) -> Void)? = nil
  ) {
    reasserting = true
    completionHandler?(Data("\(reasserting) \(String(decoding: messageData, as: UTF8.self))".utf8))
    cancelTunnelWithError(nil)
  }
}
