//
//  KeychainAgentXPC.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import os

  /// Exported by the extension to the keychain agent, which runs once in every login session.
  @objc public protocol KeychainAgentXPC {
    /// Reports whether the agent's login session is the one on the console.
    func setActive(_ active: Bool, reply: @escaping @Sendable () -> Void)
  }

  /// The extension's side: tracks the connected keychain agents and which of them
  /// runs in the session on the console.
  public final class KeychainAgentServer: NSObject, NSXPCListenerDelegate, KeychainAgentXPC,
    @unchecked Sendable
  {
    private struct Agent {
      let userID: uid_t
      var isActive = false
    }

    private struct State {
      var agents: [ObjectIdentifier: Agent] = [:]
      var active: ObjectIdentifier?
    }

    private let listener: NSXPCListener
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    override public convenience init() {
      let listener = NSXPCListener(machServiceName: BundleHelper.appGroupId)
      listener.setConnectionCodeSigningRequirement(Peer.keychainAgent.requirement)
      self.init(listener: listener)
    }

    init(listener: NSXPCListener) {
      self.listener = listener
      super.init()
      listener.delegate = self
      listener.resume()
    }

    /// The user of the login session on the console, if its agent is connected.
    public var activeUserID: uid_t? {
      state.withLockUnchecked { state in state.active.flatMap { state.agents[$0]?.userID } }
    }

    public func listener(
      _ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
      let id = ObjectIdentifier(connection)
      let userID = connection.effectiveUserIdentifier
      connection.exportedInterface = NSXPCInterface(with: KeychainAgentXPC.self)
      connection.exportedObject = self
      connection.invalidationHandler = { [weak self] in
        Log.info("Keychain agent of uid \(userID) disconnected")
        self?.update(id) { $0 = nil }
      }
      state.withLockUnchecked { $0.agents[id] = Agent(userID: userID) }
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
      update(ObjectIdentifier(connection)) { $0?.isActive = active }
    }

    /// Applies `change` to an agent and picks the active one again. The agent that
    /// reported active last wins, because during a user switch the new session can
    /// become active before the old one resigns.
    private func update(_ id: ObjectIdentifier, _ change: (inout Agent?) -> Void) {
      let (changed, userID) = state.withLockUnchecked { state in
        let before = state.active.flatMap { state.agents[$0]?.userID }
        change(&state.agents[id])
        if state.agents[id]?.isActive == true {
          state.active = id
        } else if state.active == id {
          state.active = state.agents.first { $0.value.isActive }?.key
        }
        let after = state.active.flatMap { state.agents[$0]?.userID }
        return (before != after, after)
      }
      guard changed else { return }
      Log.info(userID.map { "Active login session: uid \($0)" } ?? "No active login session")
    }
  }

  /// The keychain agent's side: a connection to the extension, not yet resumed.
  public func keychainAgentConnection() -> NSXPCConnection {
    let connection = NSXPCConnection(
      machServiceName: BundleHelper.appGroupId, options: .privileged)
    connection.setCodeSigningRequirement(Peer.tunnel.requirement)
    connection.remoteObjectInterface = NSXPCInterface(with: KeychainAgentXPC.self)
    return connection
  }

  // Both processes use the team-prefixed macOS app group as the service name.
  // The App Store re-signs builds with Apple's Mac App Store application certificate.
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
         (certificate leaf[field.1.2.840.113635.100.6.1.9] exists and
          entitlement["com.apple.developer.team-identifier"] = "\(team)"))
        """
    }
  }
#endif
