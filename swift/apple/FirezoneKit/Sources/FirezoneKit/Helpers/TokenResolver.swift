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
    /// The service of the System keychain item, the app group outside of tests.
    private let service: String
    private let systemKeychain: any Keychain

    public init(keychainAgents: KeychainAgentServer) {
      self.init(
        keychainAgents: keychainAgents, service: BundleHelper.appGroupId,
        systemKeychain: SecurityKeychain())
    }

    init(keychainAgents: KeychainAgentServer, service: String, systemKeychain: any Keychain) {
      self.keychainAgents = keychainAgents
      self.service = service
      self.systemKeychain = systemKeychain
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
        return try Token.loadFromSystemKeychain(service: service, keychain: systemKeychain)
          .map { ($0, .machine) }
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
          try Token.deleteFromSystemKeychain(service: service, keychain: systemKeychain)
        case .machine: break
        }
      } catch {
        Log.error(error)
      }
    }
  }
#endif
