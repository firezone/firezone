//
//  TokenStore.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  /// Where the app keeps the signed-in user's token.
  ///
  /// The app keeps it in the user's own keychain. Previews and tests keep it in memory.
  @MainActor
  struct TokenStore {
    let load: () throws -> Token?
    let save: (Token) throws -> Void
    let delete: () throws -> Void

    static var keychain: TokenStore {
      TokenStore(
        load: { try Token.load() },
        save: { try $0.save() },
        delete: { try Token.delete() }
      )
    }

    #if DEBUG
      static func inMemory() -> TokenStore {
        final class Slot {
          var token: Token?
        }

        let slot = Slot()

        return TokenStore(
          load: { slot.token },
          save: { slot.token = $0 },
          delete: { slot.token = nil }
        )
      }
    #endif
  }
#endif
