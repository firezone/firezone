//
//  LogoutObserver.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import SystemConfiguration

  /// Calls back on the main queue once a user has no login session left. A session that fast
  /// user switching moved to the background still counts.
  public final class LogoutObserver {
    private static let consoleUserKey = "State:/Users/ConsoleUser"

    private let store: SCDynamicStore

    /// `nil` if macOS doesn't list a login session of the user to begin with.
    public init?(userID: uid_t, onLogout: @escaping @MainActor () -> Void) {
      let user = User(id: userID, onLogout: onLogout)
      var context = SCDynamicStoreContext(
        version: 0,
        info: Unmanaged.passUnretained(user).toOpaque(),
        retain: { UnsafeRawPointer(Unmanaged<User>.fromOpaque($0).retain().toOpaque()) },
        release: { Unmanaged<User>.fromOpaque($0).release() },
        copyDescription: nil)
      let store = SCDynamicStoreCreate(
        nil, "Firezone" as CFString,
        { store, _, info in
          guard let info else { return }
          let user = Unmanaged<User>.fromOpaque(info).takeUnretainedValue()
          let isLoggedIn = LogoutObserver.isLoggedIn(user.id, in: store)
          Log.info("Login sessions changed, uid \(user.id) is logged \(isLoggedIn ? "in" : "out")")
          let onLogout = user.onLogout
          if !isLoggedIn { MainActor.assumeIsolated { onLogout() } }
        }, &context)
      guard let store,
        SCDynamicStoreSetNotificationKeys(store, [Self.consoleUserKey] as CFArray, nil),
        SCDynamicStoreSetDispatchQueue(store, .main)
      else { return nil }
      self.store = store

      if !Self.isLoggedIn(userID, in: store) { return nil }
    }

    deinit { SCDynamicStoreSetDispatchQueue(store, nil) }

    private static func isLoggedIn(_ userID: uid_t, in store: SCDynamicStore) -> Bool {
      let consoleUser = SCDynamicStoreCopyValue(store, consoleUserKey as CFString)
      return isLoggedIn(userID, consoleUser: consoleUser as? [String: Any] ?? [:])
    }

    static func isLoggedIn(_ userID: uid_t, consoleUser: [String: Any]) -> Bool {
      let sessions = consoleUser["SessionInfo"] as? [[String: Any]] ?? []
      return sessions.contains { $0["kCGSSessionUserIDKey"] as? Int == Int(userID) }
    }

    private final class User {
      let id: uid_t
      let onLogout: @MainActor () -> Void

      init(id: uid_t, onLogout: @escaping @MainActor () -> Void) {
        self.id = id
        self.onLogout = onLogout
      }
    }
  }
#endif
