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
    private let loadMachineToken: @Sendable () throws -> Token?
    private let deleteMachineToken: @Sendable () throws -> Void

    public init(
      keychainAgents: KeychainAgentServer,
      loadMachineToken: @escaping @Sendable () throws -> Token? = {
        try Token.loadFromSystemKeychain()
      },
      deleteMachineToken: @escaping @Sendable () throws -> Void = {
        try Token.deleteFromSystemKeychain()
      }
    ) {
      self.keychainAgents = keychainAgents
      self.loadMachineToken = loadMachineToken
      self.deleteMachineToken = deleteMachineToken
    }

    /// The token of the user on the console, or the machine token when they have none or
    /// nobody is on the console.
    public func resolve() -> (Token, Source)? {
      do {
        if let active = try keychainAgents.activeToken() {
          return (active.token, .user(active.userID))
        }
      } catch let error as KeychainAgentError {
        Log.warning("No token from the user on the console: \(error)")
      } catch {
        Log.error(error)
      }
      do {
        return try loadMachineToken().map { ($0, .machine) }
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
        case .machine: if rejected { try deleteMachineToken() }
        }
      } catch {
        Log.error(error)
      }
    }
  }
#endif
