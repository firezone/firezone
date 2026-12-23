//
//  KeychainAgent.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import SystemConfiguration
  import os

  // TODO: Make the reply-block methods of both protocols `async` once the minimum is macOS 14.

  /// Exported by the extension to the keychain agent, which runs once in every login session.
  @objc public protocol KeychainAgentXPC {
    /// Reports whether the agent's login session is the one on the console.
    func setActive(_ active: Bool, reply: @escaping @Sendable () -> Void)
  }

  /// Exported by the keychain agent to the extension: the token in the keychain of the
  /// agent's user, encoded as a property list, or the keychain error.
  @objc public protocol KeychainAgentTokenXPC {
    func loadToken(reply: @escaping @Sendable (Data?, NSError?) -> Void)
    func deleteToken(reply: @escaping @Sendable (NSError?) -> Void)
  }

  /// The extension's `NEMachServiceName`. The sandbox lets the agent look up only names
  /// that extend its app group, not the app group itself.
  var machServiceName: String { "\(BundleHelper.appGroupId).network-extension" }

  public enum KeychainAgentError: Error, Equatable {
    case nobodyOnConsole
    case noAgentConnected
    case noAgentActive(connectedUserIDs: [uid_t])
    case userNotConnected
    case agentFailed
  }

  /// The extension's side: tracks the connected keychain agents and which of them
  /// runs in the session on the console.
  public final class KeychainAgentServer: NSObject, NSXPCListenerDelegate, KeychainAgentXPC,
    @unchecked Sendable
  {
    private let listener: NSXPCListener
    private let machineToken: Token.Location
    private let verifiesPeers: Bool
    private let someoneIsOnConsole: @Sendable () -> Bool
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    convenience init(machineToken: Token.Location) {
      self.init(
        listener: NSXPCListener(machServiceName: machServiceName), machineToken: machineToken,
        verifiesPeers: true)
    }

    init(
      listener: NSXPCListener,
      machineToken: Token.Location,
      verifiesPeers: Bool,
      someoneIsOnConsole: @escaping @Sendable () -> Bool = {
        KeychainAgentServer.someoneIsOnConsole()
      }
    ) {
      self.listener = listener
      self.machineToken = machineToken
      self.verifiesPeers = verifiesPeers
      self.someoneIsOnConsole = someoneIsOnConsole
      super.init()
      listener.delegate = self
      listener.resume()
    }

    /// The user of the login session on the console, if its agent is connected.
    public var activeUserID: uid_t? {
      state.withLockUnchecked { $0.activeUserID }
    }

    /// The token of the user on the console and who they are, `nil` if they have none.
    public func activeToken() throws -> (token: Token, userID: uid_t)? {
      guard let agent = activeAgent() else { throw noAgentError() }
      let (encoded, error) = try call(agent.connection) { agent, reply in
        agent.loadToken { reply(($0, $1)) }
      }
      if let error { throw error }
      let token = try encoded.map { try PropertyListDecoder().decode(Token.self, from: $0) }
      return token.map { ($0, agent.userID) }
    }

    /// Deletes the token of `userID`, whether or not they are on the console.
    public func deleteToken(of userID: uid_t) throws {
      let connection = state.withLockUnchecked { state in
        state.agents.values.first { $0.userID == userID }?.connection
      }
      guard let connection else { throw KeychainAgentError.userNotConnected }
      if let error = try call(connection, { $0.deleteToken(reply: $1) }) { throw error }
    }

    public func listener(
      _ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
      let userID = connection.effectiveUserIdentifier
      let peer = Peer(connectingAs: userID)
      // Which requirement applies depends on the user, so the connection has it rather than
      // the listener. It is checked with the first message, not before this returns.
      if verifiesPeers { connection.setCodeSigningRequirement(peer.requirement) }

      guard peer == .keychainAgent else {
        connection.exportedInterface = NSXPCInterface(with: MachineTokenXPC.self)
        connection.exportedObject = MachineTokenService(location: machineToken) { [weak self] in
          (try? self?.activeToken()) != nil
        }
        connection.resume()
        return true
      }

      let id = ObjectIdentifier(connection)
      connection.exportedInterface = NSXPCInterface(with: KeychainAgentXPC.self)
      connection.exportedObject = self
      connection.remoteObjectInterface = NSXPCInterface(with: KeychainAgentTokenXPC.self)
      connection.invalidationHandler = { [weak self] in
        Log.info("Keychain agent of uid \(userID) disconnected")
        self?.update { state in
          state.agents[id] = nil
          if state.active == id { state.active = nil }
        }
      }
      Log.info("Keychain agent of uid \(userID) connected")
      connection.resume()
      return true
    }

    public func setActive(_ active: Bool, reply: @escaping @Sendable () -> Void) {
      defer { reply() }
      guard let connection = NSXPCConnection.current() else { return }
      Log.info(
        "Keychain agent of uid \(connection.effectiveUserIdentifier) reports its session "
          + (active ? "active" : "inactive"))
      let id = ObjectIdentifier(connection)
      let agent = Agent(connection: connection, userID: connection.effectiveUserIdentifier)
      update { state in
        // Only now is the agent's signature known to be valid.
        state.agents[id] = agent
        if active {
          state.active = id
        } else if state.active == id {
          state.active = nil
        }
      }
    }

    /// One agent at most is active: the last to report active, until it reports
    /// inactive or disconnects. During a user switch the new session can become
    /// active before the old one resigns, so a resignation only clears its own slot.
    private func update(_ change: (inout State) -> Void) {
      let (changed, userID) = state.withLockUnchecked { state in
        let before = state.activeUserID
        change(&state)
        return (before != state.activeUserID, state.activeUserID)
      }
      guard changed else { return }
      Log.info(userID.map { "Active login session: uid \($0)" } ?? "No active login session")
    }

    /// Returns once the agent of the user on the console has connected, which can take minutes
    /// while macOS is busy after a login. Throws if nobody is on the console, or after `timeout`.
    func waitForActiveAgent(timeout: Duration?) async throws {
      let start = ContinuousClock.now
      var nextWarning = Duration.seconds(5)
      while activeAgent() == nil {
        guard someoneIsOnConsole() else { throw KeychainAgentError.nobodyOnConsole }
        let elapsed = ContinuousClock.now - start
        if let timeout, elapsed >= timeout {
          let error = noAgentError()
          Log.error(error)
          throw error
        }
        if elapsed >= nextWarning {
          Log.warning("Still waiting for the keychain agent after \(elapsed): \(noAgentError())")
          nextWarning = elapsed + .seconds(60)
        }
        try await Task.sleep(for: elapsed < .seconds(5) ? .milliseconds(100) : .seconds(1))
      }
    }

    private func noAgentError() -> KeychainAgentError {
      let userIDs = state.withLockUnchecked { $0.agents.values.map(\.userID) }
      return userIDs.isEmpty ? .noAgentConnected : .noAgentActive(connectedUserIDs: userIDs)
    }

    /// Whether a user, rather than the login window or nobody, is on the console.
    static func someoneIsOnConsole() -> Bool {
      guard let user = SCDynamicStoreCopyConsoleUser(nil, nil, nil) as String? else {
        return false
      }
      return user != "loginwindow"
    }

    /// Calls an agent and waits for its reply.
    private func call<Reply: Sendable>(
      _ connection: NSXPCConnection,
      _ call: (any KeychainAgentTokenXPC, @escaping @Sendable (Reply) -> Void) -> Void
    ) throws -> Reply {
      let result = OSAllocatedUnfairLock<Result<Reply, any Error>?>(initialState: nil)
      let proxy = connection.synchronousRemoteObjectProxyWithErrorHandler { error in
        result.withLock { $0 = .failure(error) }
      }
      guard let agent = proxy as? any KeychainAgentTokenXPC else {
        throw KeychainAgentError.agentFailed
      }
      call(agent) { reply in result.withLock { $0 = .success(reply) } }

      guard let result = result.withLock({ $0 }) else { throw KeychainAgentError.agentFailed }
      return try result.get()
    }

    private func activeAgent() -> Agent? {
      state.withLockUnchecked { state in state.active.flatMap { state.agents[$0] } }
    }

    private struct Agent {
      let connection: NSXPCConnection
      let userID: uid_t
    }

    private struct State {
      var agents: [ObjectIdentifier: Agent] = [:]
      var active: ObjectIdentifier?

      var activeUserID: uid_t? { active.flatMap { agents[$0]?.userID } }
    }
  }

  /// The keychain agent's side: keeps a connection to the extension, reports whether
  /// its login session is the one on the console, and serves its user's token.
  @MainActor
  public final class KeychainAgentClient {
    private static let initialRetryDelay: Duration = .milliseconds(200)

    private let tokens: any KeychainAgentTokenXPC
    private let makeConnection: () -> NSXPCConnection
    private var connection: NSXPCConnection?
    private var retryDelay = initialRetryDelay
    private var isActive: Bool
    /// Why the last report failed, so that retries only log a new reason.
    private var lastError: NSError?

    public convenience init(isActive: Bool) {
      self.init(tokens: UserKeychainService(), isActive: isActive) {
        let connection = NSXPCConnection(
          machServiceName: machServiceName, options: .privileged)
        connection.setCodeSigningRequirement(Peer.tunnel.requirement)
        return connection
      }
    }

    init(
      tokens: any KeychainAgentTokenXPC,
      isActive: Bool,
      connection makeConnection: @escaping () -> NSXPCConnection
    ) {
      self.tokens = tokens
      self.isActive = isActive
      self.makeConnection = makeConnection
    }

    public func start() {
      connect()
    }

    /// Reports `active`, returning once the extension has received it or the connection failed.
    public func setActive(_ active: Bool) async {
      isActive = active
      await withCheckedContinuation { continuation in report { continuation.resume() } }
    }

    func stop() {
      let connection = self.connection
      self.connection = nil
      connection?.invalidate()
    }

    private func connect() {
      let connection = makeConnection()
      connection.remoteObjectInterface = NSXPCInterface(with: KeychainAgentXPC.self)
      connection.exportedInterface = NSXPCInterface(with: KeychainAgentTokenXPC.self)
      connection.exportedObject = tokens
      let id = ObjectIdentifier(connection)
      // The extension may not be running yet, or may be replaced or restart. A new
      // connection reports the current state again.
      let closed: @Sendable () -> Void = { [weak self] in
        Task { @MainActor in self?.reconnect(id) }
      }
      connection.interruptionHandler = closed
      connection.invalidationHandler = closed
      connection.resume()
      self.connection = connection
      report()
    }

    private func reconnect(_ id: ObjectIdentifier) {
      guard let connection, ObjectIdentifier(connection) == id else { return }
      self.connection = nil
      connection.invalidate()
      if lastError == nil { Log.debug("Connection to the tunnel closed, reconnecting") }
      let delay = retryDelay
      retryDelay = min(retryDelay * 2, .seconds(1))
      Task {
        try? await Task.sleep(for: delay)
        connect()
      }
    }

    private func report(then done: @escaping @Sendable () -> Void = {}) {
      let failed: @Sendable (any Error) -> Void = { [weak self] error in
        Task { @MainActor in
          self?.reportFailed(error)
          done()
        }
      }
      guard
        let tunnel = connection?.remoteObjectProxyWithErrorHandler(failed)
          as? any KeychainAgentXPC
      else { return done() }
      let active = isActive
      tunnel.setActive(active) { [weak self] in
        Task { @MainActor in
          self?.retryDelay = KeychainAgentClient.initialRetryDelay
          self?.lastError = nil
          Log.info("Reported this login session as \(active ? "active" : "inactive")")
          done()
        }
      }
    }

    private func reportFailed(_ error: any Error) {
      let error = error as NSError
      guard error.domain != lastError?.domain || error.code != lastError?.code else { return }
      lastError = error
      Log.warning("Can't reach the tunnel, retrying until it answers: \(error)")
    }
  }

  /// Loads and deletes the token in the keychain of the user this agent runs as, for the tunnel.
  public final class UserKeychainService: NSObject, KeychainAgentTokenXPC {
    private let location: Token.Location

    public init(location: Token.Location = .user) {
      self.location = location
    }

    public func loadToken(reply: @escaping @Sendable (Data?, NSError?) -> Void) {
      do {
        let token = try Token.load(from: location)
        Log.info("The tunnel asked for the token, " + (token == nil ? "there is none" : "found it"))
        reply(try token.map { try PropertyListEncoder().encode($0) }, nil)
      } catch {
        Log.error(error)
        reply(nil, Self.replyError(error))
      }
    }

    public func deleteToken(reply: @escaping @Sendable (NSError?) -> Void) {
      do {
        try Token.delete(from: location)
        Log.info("Deleted the token at the tunnel's request")
        reply(nil)
      } catch {
        Log.error(error)
        reply(Self.replyError(error))
      }
    }

    /// Keeps the keychain status as the code, which a bridged `KeychainError` would lose.
    private static func replyError(_ error: any Error) -> NSError {
      guard case KeychainError.appleSecError(let call, let status) = error else {
        return error as NSError
      }
      return NSError(
        domain: NSOSStatusErrorDomain, code: Int(status),
        userInfo: [NSLocalizedDescriptionKey: "\(call) returned \(status)"])
    }
  }

  // The App Store and TestFlight re-sign builds with certificates of their own, marked by the
  // fields 6.1.9 and 6.1.25.1. Those don't name our team, so the entitlement has to.
  enum Peer {
    case app, keychainAgent, tunnel

    /// Who may connect to the extension as `userID`. Everyone on the Mac shares the machine
    /// token, so only root gets to save one, and an agent never runs as root.
    init(connectingAs userID: uid_t) {
      self = userID == 0 ? .app : .keychainAgent
    }

    var requirement: String {
      let group = BundleHelper.appGroupId
      let team = group.prefix { $0 != "." }
      let app = group.dropFirst(team.count + 1)
      let identifier =
        switch self {
        case .app: "\(app)"
        case .keychainAgent: "\(app).keychain-agent"
        case .tunnel: "\(app).network-extension"
        }
      return """
        anchor apple generic and identifier "\(identifier)" and
        (certificate leaf[subject.OU] = "\(team)" or
         ((certificate leaf[field.1.2.840.113635.100.6.1.9] exists or
           certificate leaf[field.1.2.840.113635.100.6.1.25.1] exists) and
          entitlement["com.apple.developer.team-identifier"] = "\(team)"))
        """
    }
  }
#endif
