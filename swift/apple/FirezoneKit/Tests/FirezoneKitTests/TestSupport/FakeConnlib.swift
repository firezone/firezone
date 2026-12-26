//
//  FakeConnlib.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation

@testable import FirezoneKit

/// Records what the tunnel asks of connlib and emits the events a test chooses.
///
/// `rust/client-ffi/src/lib.rs` shows what it imitates:
/// - Disconnecting or dropping a session shuts it down, which ends its event stream.
/// - Connecting returns before the portal has answered.
final class FakeConnlib: Connlib.Bindings, @unchecked Sendable {
  private let lock = NSLock()
  private var connections: [Session] = []
  private var connectError: (any Error)?
  private var accepted = 0

  /// Every session the tunnel started, oldest first.
  var sessions: [Session] { lock.withLock { connections } }

  /// Makes every following connect fail with `error`.
  func failConnecting(with error: any Error) {
    lock.withLock { connectError = error }
  }

  /// Waits for the tunnel to start its next session and emits what follows a portal
  /// accepting the token.
  @discardableResult
  func acceptSession(
    accountSlug: String = "example-corp", actorName: String = "Jane Doe", resources: [Resource] = []
  ) async throws -> Session {
    try await waitUntil { lock.withLock { connections.count > accepted } }
    let session = lock.withLock {
      accepted += 1
      return connections[accepted - 1]
    }

    session.emit(
      .tunInterfaceUpdated(
        ipv4: "100.64.0.1", ipv6: "fd00:2021:1111::1", dns: ["100.100.111.1"], searchDomain: nil,
        ipv4Routes: [], ipv6Routes: []))
    session.emit(.resourcesUpdated(resources))
    session.emit(.connectedToPortal(accountSlug: accountSlug, actorName: actorName))
    return session
  }

  func openSession(_ config: Connlib.Config) throws -> (
    session: any Connlib.Session, events: any Connlib.EventStream
  ) {
    try lock.withLock {
      if let connectError { throw connectError }

      let session = Session(config: config)
      connections.append(session)
      return (session: Handle(session), events: session)
    }
  }

  func configureLogging(logDir: String, logFilter: String, flowLogsDir: String?) {}
  var isStreamingLogs: Bool { false }
  var logCleanupInterval: Duration { .seconds(3600) }
  func enforceLogSizeLimit(in logDirs: [String]) -> UInt64 { 0 }
  func uploadFlowLogs(in spoolDir: String) {}
  func hash(deviceId: String) -> String { deviceId }

  /// A session as the test sees it. The tunnel owns it through `Handle`, so holding on to
  /// this does not keep the session running.
  final class Session: Connlib.EventStream, @unchecked Sendable {
    enum Command: Equatable {
      case setInternetResourceState(Bool)
      case setAdditionalHostCandidates([String])
      case reset(Connlib.ResetReason)
      case setForceRelayedConnections(Bool)
    }

    let config: Connlib.Config

    private let events: AsyncStream<Connlib.Event>
    private let continuation: AsyncStream<Connlib.Event>.Continuation
    private let lock = NSLock()
    private var received: [Command] = []
    private var ended = false

    var commands: [Command] { lock.withLock { received } }
    var hasEnded: Bool { lock.withLock { ended } }

    fileprivate init(config: Connlib.Config) {
      self.config = config
      (events, continuation) = AsyncStream.makeStream()
    }

    func emit(_ event: Connlib.Event) {
      continuation.yield(event)
    }

    func nextEvent() async -> Connlib.Event? {
      // UniFFI's async calls ignore cancellation, so wait in a task that cancelling the caller
      // does not reach.
      await Task { [events] in await events.first { _ in true } }.value
    }

    fileprivate func record(_ command: Command) {
      lock.withLock { received.append(command) }
    }

    fileprivate func end() {
      lock.withLock { ended = true }
      continuation.finish()
    }
  }

  private final class Handle: Connlib.Session {
    private let session: Session

    init(_ session: Session) { self.session = session }
    deinit { session.end() }

    func disconnect() { session.end() }
    func setInternetResourceState(active: Bool) {
      session.record(.setInternetResourceState(active))
    }
    func setAdditionalHostCandidates(ips: [String]) {
      session.record(.setAdditionalHostCandidates(ips))
    }
    /// Not recorded: the tunnel sends the resolvers of the machine the tests run on.
    func setDns(dnsServers: [String]) {}
    func reset(reason: Connlib.ResetReason) { session.record(.reset(reason)) }
    func setForceRelayedConnections(enabled: Bool) {
      session.record(.setForceRelayedConnections(enabled))
    }
  }
}
