//
//  TunnelXPC.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation

  /// Exported by the app or CLI so the extension can deliver individual updates.
  @objc protocol AppXPC {
    func stateChanged(_ data: Data, subscription: String)
  }

  /// Exported by the extension. A nil subscription token stops delivery on this connection.
  @objc protocol TunnelXPC {
    func subscribe(_ token: String?)
    func send(_ message: Data, reply: @escaping @Sendable (Data?) -> Void)
  }

  /// The extension supplies one handler per connection to answer encoded provider requests.
  public protocol XPCRequestHandler: Sendable {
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

  /// Accepts signed app and CLI connections for the lifetime of the system extension.
  public final class TunnelXPCListener: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let broadcaster: XPCUpdateBroadcaster
    private let makeHandler: @Sendable () -> any XPCRequestHandler

    public convenience init(
      broadcaster: XPCUpdateBroadcaster,
      makeHandler: @escaping @Sendable () -> any XPCRequestHandler
    ) {
      let listener = NSXPCListener(machServiceName: BundleHelper.appGroupId)
      listener.setConnectionCodeSigningRequirement(Peer.app.requirement)
      self.init(listener: listener, broadcaster: broadcaster, makeHandler: makeHandler)
    }

    init(
      listener: NSXPCListener, broadcaster: XPCUpdateBroadcaster = XPCUpdateBroadcaster(),
      makeHandler: @escaping @Sendable () -> any XPCRequestHandler
    ) {
      self.broadcaster = broadcaster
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
      connection.remoteObjectInterface = NSXPCInterface(with: AppXPC.self)
      let endpoint = TunnelEndpoint(requestHandler: makeHandler(), broadcaster: broadcaster)
      connection.exportedObject = endpoint
      broadcaster.register(connection, id: endpoint.id)
      connection.resume()
      return true
    }

    private final class TunnelEndpoint: NSObject, TunnelXPC {
      let id = UUID()
      let broadcaster: XPCUpdateBroadcaster
      let requestHandler: any XPCRequestHandler

      init(requestHandler: any XPCRequestHandler, broadcaster: XPCUpdateBroadcaster) {
        self.broadcaster = broadcaster
        self.requestHandler = requestHandler
      }

      func subscribe(_ token: String?) {
        broadcaster.subscribe(id, token: token)
      }

      func send(_ message: Data, reply: @escaping @Sendable (Data?) -> Void) {
        requestHandler.handle(message, reply: reply)
      }
    }
  }

  /// The app or CLI shares one connection for requests and a single update stream.
  /// A replacement connection resubscribes to receive the current values again.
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
    // A connection can outlive a subscription. Check both IDs to ignore stale callbacks.
    private var connectionID = UUID()
    private var subscription: (token: String, stream: AsyncStream<TunnelUpdate>.Continuation)?
    private var reconnect: Task<Void, Never>?
    private var retryDelay: Duration = .milliseconds(200)

    init(connect: @escaping () -> NSXPCConnection) {
      self.connect = connect
    }

    private func open() -> NSXPCConnection {
      if let connection { return connection }

      let connection = connect()
      let id = UUID()
      connectionID = id
      connection.remoteObjectInterface = NSXPCInterface(with: TunnelXPC.self)
      connection.exportedInterface = NSXPCInterface(with: AppXPC.self)
      connection.exportedObject = UpdateReceiver { [weak self] data, token in
        // Preserve the order of callbacks from the connection's serial queue.
        DispatchQueue.main.async {
          guard let self, self.connection != nil, self.connectionID == id,
            self.subscription?.token == token
          else { return }
          self.retryDelay = .milliseconds(200)
          guard let update = try? PropertyListDecoder().decode(TunnelUpdate.self, from: data)
          else {
            Log.debug("Ignoring an unknown tunnel state update")
            return
          }
          self.subscription?.stream.yield(update)
        }
      }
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
      guard connectionID == id, let connection else { return }
      self.connection = nil
      connection.invalidate()
      guard subscription != nil else { return }

      // A system extension replacement can outlast the first reconnection.
      reconnect?.cancel()
      reconnect = Task { [weak self, retryDelay] in
        do { try await Task.sleep(for: retryDelay) } catch { return }
        guard let self, let subscription = self.subscription else { return }
        self.retryDelay = min(retryDelay * 2, .seconds(5))
        self.subscribe(subscription.token)
      }
    }

    func tunnelUpdates() -> AsyncStream<TunnelUpdate> {
      let token = UUID().uuidString
      let (updates, stream) = AsyncStream.makeStream(of: TunnelUpdate.self)
      stream.onTermination = { [weak self] _ in
        Task { @MainActor in
          guard let self, self.subscription?.token == token else { return }
          self.subscription = nil
          self.reconnect?.cancel()
          (self.connection?.remoteObjectProxy as? any TunnelXPC)?.subscribe(nil)
        }
      }
      reconnect?.cancel()
      subscription?.stream.finish()
      subscription = (token, stream)
      subscribe(token)
      return updates
    }

    private func subscribe(_ token: String) {
      let connection = open()
      let id = connectionID
      let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable [weak self] _ in
        Task { @MainActor in self?.disconnect(id) }
      }
      guard let tunnel = proxy as? any TunnelXPC else { return disconnect(id) }
      tunnel.subscribe(token)
    }

    private final class UpdateReceiver: NSObject, AppXPC {
      let receive: @Sendable (Data, String) -> Void

      init(receive: @escaping @Sendable (Data, String) -> Void) {
        self.receive = receive
      }

      func stateChanged(_ data: Data, subscription: String) {
        receive(data, subscription)
      }
    }

    func send(_ message: ProviderMessage) async throws -> Data? {
      let data = try PropertyListEncoder().encode(message)
      let connection = open()
      let id = connectionID
      do {
        return try await withCheckedThrowingContinuation { continuation in
          let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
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
