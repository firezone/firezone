//
//  TokenResolver.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation

  /// Chooses the token the tunnel starts with and deletes it again.
  public struct TokenResolver: Sendable {
    /// Where the token of a start comes from.
    public enum Source: Equatable, Sendable {
      /// The token of this macOS user, through their keychain agent.
      case user(uid_t)
      /// The System keychain item, provisioned for the whole machine. The tunnel only
      /// deletes it once the portal rejects it.
      case machine
    }

    private let keychainAgents: KeychainAgentServer
    private let machineToken: Token.Location
    private let agentTimeout: Duration

    public init() {
      self.init(
        keychainAgents: KeychainAgentServer(),
        machineToken: .system(service: BundleHelper.appGroupId, keychain: SecurityKeychain()))
    }

    init(
      keychainAgents: KeychainAgentServer, machineToken: Token.Location,
      agentTimeout: Duration = .seconds(5)
    ) {
      self.keychainAgents = keychainAgents
      self.machineToken = machineToken
      self.agentTimeout = agentTimeout
    }

    /// The token of the user on the console, or the machine token when they have none or
    /// nobody is on the console. Without a machine token to fall back to, it waits for the
    /// user's keychain agent until cancelled.
    public func resolve() async -> (Token, Source)? {
      let machine = loadMachineToken()
      do {
        try await keychainAgents.waitForActiveAgent(timeout: machine == nil ? nil : agentTimeout)
        if let active = try keychainAgents.activeToken() {
          Log.info("Using the token of uid \(active.userID)")
          return (active.token, .user(active.userID))
        }
      } catch is CancellationError {
        return nil
      } catch let error as KeychainAgentError {
        Log.warning("No token from the user on the console: \(error)")
      } catch {
        Log.error(error)
      }
      guard let machine else { return nil }
      Log.info("Using the machine token")
      return (machine, .machine)
    }

    private func loadMachineToken() -> Token? {
      do {
        return try Token.load(from: machineToken)
      } catch {
        Log.error(error)
        return nil
      }
    }

    /// Deletes the token the tunnel started with. The machine token goes only once the
    /// portal rejects it.
    public func delete(from source: Source, rejected: Bool) {
      do {
        switch source {
        case .user(let userID): try keychainAgents.deleteToken(of: userID)
        case .machine where rejected:
          try Token.delete(from: machineToken)
        case .machine: break
        }
      } catch {
        Log.error(error)
      }
    }
  }
#endif
