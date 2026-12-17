//
//  TunnelXPC.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import os

  /// The app or CLI exports this so the extension can call it with tunnel updates,
  /// one encoded `TunnelUpdate` per call.
  @objc protocol TunnelXPCSubscriber {
    func tunnelUpdated(_ update: Data)
  }

  /// Exported by the extension. A connection that subscribes receives the
  /// current values and then every update until it closes.
  @objc protocol TunnelXPC {
    func subscribe()
    func send(_ message: Data, reply: @escaping @Sendable (Data?) -> Void)
    /// Writes an archive of the extension's logs into `file` and reports whether that worked.
    func exportLogs(to file: FileHandle, reply: @escaping @Sendable (Bool) -> Void)
  }

  /// The extension's XPC service. It accepts signed app and CLI connections for
  /// the lifetime of the system extension and sends them tunnel updates.
  public final class TunnelXPCServer: NSObject, NSXPCListenerDelegate, TunnelXPC,
    @unchecked Sendable
  {
    public typealias RequestHandler =
      @Sendable (_ message: Data, _ reply: @escaping @Sendable (Data?) -> Void) -> Void

    private struct State {
      var subscribers: [ObjectIdentifier: NSXPCConnection] = [:]
      var currentValues: [Data] = []
    }

    private let listener: NSXPCListener
    private let handle: RequestHandler
    private let writeLogs: @Sendable (FileHandle) throws -> Void
    // Subscribing, replaying the current values and publishing are ordered by this lock.
    // Only one-way XPC sends run under it.
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    public convenience init(
      handle: @escaping RequestHandler,
      writeLogs: @escaping @Sendable (FileHandle) throws -> Void
    ) {
      let listener = NSXPCListener(machServiceName: BundleHelper.appGroupId)
      listener.setConnectionCodeSigningRequirement(Peer.app.requirement)
      self.init(listener: listener, handle: handle, writeLogs: writeLogs)
    }

    init(
      listener: NSXPCListener, handle: @escaping RequestHandler,
      writeLogs: @escaping @Sendable (FileHandle) throws -> Void
    ) {
      self.listener = listener
      self.handle = handle
      self.writeLogs = writeLogs
      super.init()
      listener.delegate = self
      listener.resume()
    }

    public func listener(
      _ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
      let id = ObjectIdentifier(connection)
      connection.exportedInterface = NSXPCInterface(with: TunnelXPC.self)
      connection.remoteObjectInterface = NSXPCInterface(with: TunnelXPCSubscriber.self)
      connection.exportedObject = self
      connection.invalidationHandler = { [weak self] in
        self?.state.withLockUnchecked { $0.subscribers[id] = nil }
      }
      connection.resume()
      return true
    }

    /// Sends `update` to every subscriber. A later subscriber starts with `currentValues`.
    public func publish(_ update: TunnelUpdate, currentValues: [TunnelUpdate]) throws {
      let encoder = PropertyListEncoder()
      let data = try encoder.encode(update)
      let currentValues = try currentValues.map { try encoder.encode($0) }
      state.withLockUnchecked { state in
        state.currentValues = currentValues
        for subscriber in state.subscribers.values { TunnelXPCServer.send(data, to: subscriber) }
      }
    }

    /// A VPN session can end while the app and CLI remain connected.
    public func clearCurrentValues() {
      state.withLockUnchecked { $0.currentValues = [] }
    }

    func subscribe() {
      guard let connection = NSXPCConnection.current() else { return }
      state.withLockUnchecked { state in
        state.subscribers[ObjectIdentifier(connection)] = connection
        for update in state.currentValues { TunnelXPCServer.send(update, to: connection) }
      }
    }

    private static func send(_ update: Data, to connection: NSXPCConnection) {
      (connection.remoteObjectProxy as? any TunnelXPCSubscriber)?.tunnelUpdated(update)
    }

    func send(_ message: Data, reply: @escaping @Sendable (Data?) -> Void) {
      handle(message, reply)
    }

    func exportLogs(to file: FileHandle, reply: @escaping @Sendable (Bool) -> Void) {
      do {
        try writeLogs(file)
        reply(true)
      } catch {
        Log.error(error)
        reply(false)
      }
    }
  }

  /// The app's or CLI's side. Requests share one connection that is opened on
  /// first use. Every update stream has a connection of its own.
  @MainActor
  final class XPCTransport: IPCTransport {
    static let shared = XPCTransport {
      let connection = NSXPCConnection(
        machServiceName: BundleHelper.appGroupId, options: .privileged)
      connection.setCodeSigningRequirement(Peer.tunnel.requirement)
      return connection
    }

    private let connect: () -> NSXPCConnection
    private var requests: NSXPCConnection?

    init(connect: @escaping () -> NSXPCConnection) {
      self.connect = connect
    }

    func send(_ message: ProviderMessage) async throws -> Data? {
      let data = try PropertyListEncoder().encode(message)
      return try await call { $0.send(data, reply: $1) }
    }

    func exportLogs(to file: FileHandle) async throws {
      let written = try await call { $0.exportLogs(to: file, reply: $1) }
      if !written { throw IPCClient.Error.noIPCData }
    }

    private func call<Reply: Sendable>(
      _ request: (any TunnelXPC, @escaping @Sendable (Reply) -> Void) -> Void
    ) async throws -> Reply {
      let connection = requests ?? openRequests()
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
          request(tunnel) { continuation.resume(returning: $0) }
        }
      } catch {
        closeRequests(ObjectIdentifier(connection))
        throw error
      }
    }

    private func openRequests() -> NSXPCConnection {
      let connection = connect()
      let id = ObjectIdentifier(connection)
      connection.remoteObjectInterface = NSXPCInterface(with: TunnelXPC.self)
      let closed: @Sendable () -> Void = { [weak self] in
        Task { @MainActor in self?.closeRequests(id) }
      }
      connection.interruptionHandler = closed
      connection.invalidationHandler = closed
      requests = connection
      connection.resume()
      return connection
    }

    private func closeRequests(_ id: ObjectIdentifier) {
      guard let requests, ObjectIdentifier(requests) == id else { return }
      self.requests = nil
      requests.invalidate()
    }

    func tunnelUpdates() -> AsyncStream<TunnelUpdate> {
      let (updates, stream) = AsyncStream.makeStream(of: TunnelUpdate.self)
      let task = Task { [weak self] in
        // A system extension replacement can outlast the first reconnection.
        var retryDelay: Duration = .milliseconds(200)
        while let received = await self?.subscribe(yieldingTo: stream), !Task.isCancelled {
          if received { retryDelay = .milliseconds(200) }
          do { try await Task.sleep(for: retryDelay) } catch { return }
          retryDelay = min(retryDelay * 2, .seconds(5))
        }
      }
      stream.onTermination = { _ in task.cancel() }
      return updates
    }

    /// Subscribes on a new connection and returns once it closes or the task is
    /// cancelled. Reports whether the extension sent anything.
    private func subscribe(
      yieldingTo stream: AsyncStream<TunnelUpdate>.Continuation
    ) async -> Bool {
      // The connection delivers on its own serial queue. This stream keeps that order.
      let (incoming, receiver) = AsyncStream.makeStream(of: Data.self)
      let connection = connect()
      connection.remoteObjectInterface = NSXPCInterface(with: TunnelXPC.self)
      connection.exportedInterface = NSXPCInterface(with: TunnelXPCSubscriber.self)
      connection.exportedObject = UpdateReceiver { receiver.yield($0) }
      connection.interruptionHandler = { receiver.finish() }
      connection.invalidationHandler = { receiver.finish() }
      connection.resume()
      defer { connection.invalidate() }

      let proxy = connection.remoteObjectProxyWithErrorHandler { _ in receiver.finish() }
      guard let tunnel = proxy as? any TunnelXPC else { return false }
      tunnel.subscribe()

      var received = false
      for await data in incoming {
        received = true
        guard let update = try? PropertyListDecoder().decode(TunnelUpdate.self, from: data)
        else {
          Log.debug("Ignoring an unknown tunnel update")
          continue
        }
        stream.yield(update)
      }
      return received
    }

    private final class UpdateReceiver: NSObject, TunnelXPCSubscriber {
      let receive: @Sendable (Data) -> Void

      init(receive: @escaping @Sendable (Data) -> Void) {
        self.receive = receive
      }

      func tunnelUpdated(_ update: Data) {
        receive(update)
      }
    }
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
#endif
