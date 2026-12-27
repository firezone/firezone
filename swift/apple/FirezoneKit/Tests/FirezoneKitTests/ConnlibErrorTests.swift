//
//  ConnlibErrorTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
import Testing

@testable import FirezoneKit

@Suite("Connlib.Error Tests")
struct ConnlibErrorTests {
  @Test("A disconnect carries its reason in userInfo")
  func disconnectCarriesItsReasonInUserInfo() {
    let error = Connlib.Error.disconnected("revoked") as NSError

    #expect(error.userInfo["reason"] as? String == "revoked")
  }

  @Test("The reason is the description once only the user info crosses over")
  func reasonIsTheDescriptionOnceOnlyTheUserInfoCrossesOver() {
    let error = Connlib.Error.sessionExpired("expired") as NSError
    let received = NSError(domain: error.domain, code: error.code, userInfo: error.userInfo)

    #expect(received.localizedDescription == "expired")
  }
}
