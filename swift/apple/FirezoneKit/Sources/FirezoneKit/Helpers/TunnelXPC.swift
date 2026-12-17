//
//  TunnelXPC.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation

  @objc protocol TunnelXPC {
    func send(_ message: Data, reply: @escaping @Sendable (Data?) -> Void)
  }

  public protocol TunnelMessageHandler: Sendable {
    func handle(_ message: Data, reply: @escaping @Sendable (Data?) -> Void)
  }

  // Both processes use the team-prefixed macOS app group as the service name.
  // The App Store re-signs builds with Apple's Mac App Store application certificate.
  private enum Peer {
    case app, tunnel

    var requirement: String {
      let group = BundleHelper.appGroupId
      let team = group.prefix { $0 != "." }
      let app = group.dropFirst(team.count + 1)
      let identifier = self == .app ? String(app) : "\(app).network-extension"
      return """
        anchor apple generic and identifier "\(identifier)" and
        (certificate leaf[subject.OU] = "\(team)" or
         (certificate leaf[field.1.2.840.113635.100.6.1.9] exists and
          entitlement["com.apple.developer.team-identifier"] = "\(team)"))
        """
    }
  }

  public final class TunnelXPCListener: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let makeHandler: @Sendable () -> any TunnelMessageHandler

    public convenience init(makeHandler: @escaping @Sendable () -> any TunnelMessageHandler) {
      let listener = NSXPCListener(machServiceName: BundleHelper.appGroupId)
      listener.setConnectionCodeSigningRequirement(Peer.app.requirement)
      self.init(listener: listener, makeHandler: makeHandler)
    }

    init(listener: NSXPCListener, makeHandler: @escaping @Sendable () -> any TunnelMessageHandler) {
      self.listener = listener
      self.makeHandler = makeHandler
      super.init()
      listener.delegate = self
      listener.resume()
    }

    public func listener(
      _ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
      connection.exportedInterface = NSXPCInterface(with: TunnelXPC.self)
      connection.exportedObject = Endpoint(handler: makeHandler())
      connection.resume()
      return true
    }

    private final class Endpoint: NSObject, TunnelXPC {
      let handler: any TunnelMessageHandler

      init(handler: any TunnelMessageHandler) {
        self.handler = handler
      }

      func send(_ message: Data, reply: @escaping @Sendable (Data?) -> Void) {
        handler.handle(message, reply: reply)
      }
    }
  }

  @MainActor
  final class XPCTransport: IPCTransport {
    static let shared = XPCTransport {
      let connection = NSXPCConnection(
        machServiceName: BundleHelper.appGroupId, options: .privileged)
      connection.setCodeSigningRequirement(Peer.tunnel.requirement)
      return connection
    }

    private let connect: () -> NSXPCConnection
    private var connection: NSXPCConnection?
    private var generation = UUID()

    init(connect: @escaping () -> NSXPCConnection) {
      self.connect = connect
    }

    private func open() -> NSXPCConnection {
      if let connection { return connection }

      let connection = connect()
      let id = UUID()
      generation = id
      connection.remoteObjectInterface = NSXPCInterface(with: TunnelXPC.self)
      let disconnected: @Sendable () -> Void = { [weak self] in
        Task { @MainActor in self?.disconnect(id) }
      }
      connection.interruptionHandler = disconnected
      connection.invalidationHandler = disconnected
      self.connection = connection
      connection.resume()
      return connection
    }

    private func disconnect(_ id: UUID) {
      guard generation == id else { return }
      connection?.invalidate()
      connection = nil
    }

    func send(_ message: ProviderMessage) async throws -> Data? {
      let data = try PropertyListEncoder().encode(message)
      let connection = open()
      let id = generation
      do {
        return try await withCheckedThrowingContinuation { continuation in
          let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            continuation.resume(throwing: error)
          }
          guard let tunnel = proxy as? any TunnelXPC else {
            continuation.resume(throwing: IPCClient.Error.noIPCData)
            return
          }
          // NSXPCConnection calls exactly one of the reply and error handlers.
          tunnel.send(data) { continuation.resume(returning: $0) }
        }
      } catch {
        disconnect(id)
        throw error
      }
    }
  }
#endif
