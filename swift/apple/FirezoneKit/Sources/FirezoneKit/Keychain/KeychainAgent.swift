//
//  KeychainAgent.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import Security
  import SystemConfiguration
  import os

  // TODO: Make the reply-block methods of both protocols `async` once the minimum is macOS 14.

  /// Exported by the extension to the keychain agent, which runs once in every login session.
  @objc public protocol KeychainAgentXPC {
    /// Reports whether the agent's login session is the one on the console.
    func setActive(_ active: Bool, reply: @escaping @Sendable () -> Void)
    /// Adds a line of the agent's log to the extension's, which streams it to Sentry.
    func log(_ message: String, severity: String)
  }

  /// Exported by the keychain agent to the extension: the token in the keychain of the
  /// agent's user, encoded as a property list, or the keychain error.
  @objc public protocol KeychainAgentTokenXPC {
    func loadToken(reply: @escaping @Sendable (Data?, NSError?) -> Void)
    func deleteToken(reply: @escaping @Sendable (NSError?) -> Void)
  }

  /// The extension's `NEMachServiceName`. The sandbox lets the agent look up only names
  /// that extend its app group, not the app group itself.
  private var machServiceName: String { "\(BundleHelper.appGroupId).network-extension" }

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
    private let someoneIsOnConsole: @Sendable () -> Bool
    private let writeLog: @Sendable (LogWriter.Severity, String) -> Void
    private let checkOwnSignature: () -> Void
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    override public convenience init() {
      let listener = NSXPCListener(machServiceName: machServiceName)
      listener.setConnectionCodeSigningRequirement(Peer.keychainAgent.requirement)
      self.init(listener: listener, checkOwnSignature: Peer.tunnel.checkOwnSignature)
    }

    init(
      listener: NSXPCListener,
      someoneIsOnConsole: @escaping @Sendable () -> Bool = {
        KeychainAgentServer.someoneIsOnConsole()
      },
      writeLog: @escaping @Sendable (LogWriter.Severity, String) -> Void = {
        Log.write(severity: $0, message: $1)
      },
      checkOwnSignature: @escaping () -> Void = {}
    ) {
      self.listener = listener
      self.someoneIsOnConsole = someoneIsOnConsole
      self.writeLog = writeLog
      self.checkOwnSignature = checkOwnSignature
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
      let agent = try waitForActiveAgent()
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
      let id = ObjectIdentifier(connection)
      let userID = connection.effectiveUserIdentifier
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
      state.withLockUnchecked { $0.agents[id] = Agent(connection: connection, userID: userID) }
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
      update { state in
        if active {
          state.active = id
        } else if state.active == id {
          state.active = nil
        }
      }
    }

    public func log(_ message: String, severity: String) {
      guard let connection = NSXPCConnection.current(),
        let severity = LogWriter.Severity(rawValue: severity)
      else { return }
      writeLog(severity, "Keychain agent of uid \(connection.effectiveUserIdentifier): \(message)")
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

    /// The agent on the console. At login, the tunnel can start before the agent has
    /// connected, so it gets a few seconds to do so, unless nobody is on the console.
    private func waitForActiveAgent() throws -> Agent {
      let deadline = ContinuousClock.now + .seconds(5)
      var agent = activeAgent()
      if agent == nil, !someoneIsOnConsole() {
        throw KeychainAgentError.nobodyOnConsole
      }
      while agent == nil, ContinuousClock.now < deadline {
        Thread.sleep(forTimeInterval: 0.1)
        agent = activeAgent()
      }
      if let agent { return agent }
      let userIDs = state.withLockUnchecked { $0.agents.values.map(\.userID) }
      let error: KeychainAgentError =
        userIDs.isEmpty ? .noAgentConnected : .noAgentActive(connectedUserIDs: userIDs)
      Log.error(error)
      checkOwnSignature()
      throw error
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
    private static let maxPendingLogs = 100

    private let tokens: any KeychainAgentTokenXPC
    private let makeConnection: () -> NSXPCConnection
    private let checkOwnSignature: () -> Void
    private var connection: NSXPCConnection?
    private var retryDelay = initialRetryDelay
    private var isActive: Bool
    private var isConnected = false
    /// Why the last report failed, so that retries only log a new reason.
    private var lastError: NSError?
    /// Lines logged while the tunnel can't be reached.
    private var pendingLogs: [(severity: LogWriter.Severity, message: String)] = []

    public convenience init(isActive: Bool) {
      self.init(
        tokens: UserKeychainService(), isActive: isActive,
        checkOwnSignature: Peer.keychainAgent.checkOwnSignature
      ) {
        let connection = NSXPCConnection(
          machServiceName: machServiceName, options: .privileged)
        connection.setCodeSigningRequirement(Peer.tunnel.requirement)
        return connection
      }
      Log.forward(to: { [weak self] severity, message in
        Task { @MainActor in self?.log(severity, message) }
      })
    }

    init(
      tokens: any KeychainAgentTokenXPC,
      isActive: Bool,
      checkOwnSignature: @escaping () -> Void = {},
      connection makeConnection: @escaping () -> NSXPCConnection
    ) {
      self.tokens = tokens
      self.isActive = isActive
      self.checkOwnSignature = checkOwnSignature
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

    /// Sends a log line to the tunnel once it can be reached.
    func log(_ severity: LogWriter.Severity, _ message: String) {
      if pendingLogs.count == Self.maxPendingLogs { pendingLogs.removeFirst() }
      pendingLogs.append((severity, message))
      if isConnected { sendLogs() }
    }

    private func sendLogs() {
      guard let tunnel = connection?.remoteObjectProxy as? any KeychainAgentXPC else { return }
      for (severity, message) in pendingLogs {
        tunnel.log(message, severity: severity.rawValue)
      }
      pendingLogs = []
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
      if isConnected { Log.debug("Connection to the tunnel closed, reconnecting") }
      isConnected = false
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
          self?.isConnected = true
          self?.lastError = nil
          self?.sendLogs()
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
      checkOwnSignature()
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
  private enum Peer {
    case keychainAgent, tunnel

    var requirement: String {
      let group = BundleHelper.appGroupId
      let team = group.prefix { $0 != "." }
      let app = group.dropFirst(team.count + 1)
      let identifier = self == .keychainAgent ? "\(app).keychain-agent" : "\(app).network-extension"
      return """
        anchor apple generic and identifier "\(identifier)" and
        (certificate leaf[subject.OU] = "\(team)" or
         ((certificate leaf[field.1.2.840.113635.100.6.1.9] exists or
           certificate leaf[field.1.2.840.113635.100.6.1.25.1] exists) and
          entitlement["com.apple.developer.team-identifier"] = "\(team)"))
        """
    }

    /// Logs an error if this process, being `self`, doesn't meet the requirement the other
    /// side has for it. XPC drops such a connection without telling either side why.
    func checkOwnSignature() {
      Task.detached {
        var code: SecCode?
        var requirement: SecRequirement?
        var status = SecCodeCopySelf([], &code)
        if status == errSecSuccess {
          status = SecRequirementCreateWithString(self.requirement as CFString, [], &requirement)
        }
        if status == errSecSuccess, let code {
          status = SecCodeCheckValidity(code, [], requirement)
        }
        guard status != errSecSuccess else { return }
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "unknown error"
        Log.error(
          NSError(
            domain: NSOSStatusErrorDomain, code: Int(status),
            userInfo: [
              NSLocalizedDescriptionKey:
                "The \(self) fails its own code signing requirement: \(reason) (\(status))"
            ]))
      }
    }
  }
#endif
