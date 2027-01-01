//
//  LogoutObserverTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import Testing

  @testable import FirezoneKit

  @Suite("Logout observer")
  struct LogoutObserverTests {
    @Test("A user in the background is still logged in")
    func backgroundSession() {
      let consoleUser: [String: Any] = [
        "UID": 502,
        "SessionInfo": [
          ["kCGSSessionUserIDKey": 501, "kCGSSessionOnConsoleKey": false],
          ["kCGSSessionUserIDKey": 502, "kCGSSessionOnConsoleKey": true],
        ] as [[String: Any]],
      ]

      #expect(LogoutObserver.isLoggedIn(501, consoleUser: consoleUser))
      #expect(LogoutObserver.isLoggedIn(502, consoleUser: consoleUser))
      #expect(!LogoutObserver.isLoggedIn(503, consoleUser: consoleUser))
    }

    @Test("Nobody is logged in at the login window")
    func loginWindow() {
      #expect(!LogoutObserver.isLoggedIn(501, consoleUser: [:]))
      #expect(!LogoutObserver.isLoggedIn(501, consoleUser: ["Name": "loginwindow"]))
    }
  }
#endif
