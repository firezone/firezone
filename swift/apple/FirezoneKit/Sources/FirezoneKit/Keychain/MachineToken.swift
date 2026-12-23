//
//  MachineToken.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation

  /// Exported by the extension to the app running as root: replaces the machine token, encoded
  /// as a property list. Replies whether the user on the console has a token of their own,
  /// which the tunnel prefers.
  @objc protocol MachineTokenXPC {
    func saveToken(_ encoded: Data, reply: @escaping @Sendable (Bool, NSError?) -> Void)
  }

  public enum MachineToken {
    /// Has the extension save `token` for the whole machine, which it only does for root.
    /// Returns whether the user on the console has a token of their own, which the tunnel
    /// prefers.
    public static func save(_ token: Token) async throws -> Bool {
      let encoded = try PropertyListEncoder().encode(token)
      let connection = NSXPCConnection(machServiceName: machServiceName, options: .privileged)
      connection.setCodeSigningRequirement(Peer.tunnel.requirement)
      connection.remoteObjectInterface = NSXPCInterface(with: MachineTokenXPC.self)
      connection.resume()
      defer { connection.invalidate() }

      return try await withCheckedThrowingContinuation { continuation in
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
          continuation.resume(throwing: error)
        }
        guard let tunnel = proxy as? any MachineTokenXPC else {
          continuation.resume(throwing: CocoaError(.xpcConnectionInvalid))
          return
        }
        tunnel.saveToken(encoded) { userHasToken, error in
          if let error {
            continuation.resume(throwing: error)
          } else {
            continuation.resume(returning: userHasToken)
          }
        }
      }
    }
  }

  /// Saves the machine token in the extension, so that the extension can read it back.
  final class MachineTokenService: NSObject, MachineTokenXPC {
    private let location: Token.Location
    private let userHasToken: @Sendable () -> Bool

    init(location: Token.Location, userHasToken: @escaping @Sendable () -> Bool) {
      self.location = location
      self.userHasToken = userHasToken
    }

    func saveToken(_ encoded: Data, reply: @escaping @Sendable (Bool, NSError?) -> Void) {
      do {
        try PropertyListDecoder().decode(Token.self, from: encoded).save(to: location)
        Log.info("Saved the machine token")
        reply(userHasToken(), nil)
      } catch {
        Log.error(error)
        let domain = (error as NSError).domain
        let userInfo = [NSLocalizedDescriptionKey: error.localizedDescription]
        reply(false, NSError(domain: domain, code: (error as NSError).code, userInfo: userInfo))
      }
    }
  }
#endif
