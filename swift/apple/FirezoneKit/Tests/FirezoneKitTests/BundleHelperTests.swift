//
//  BundleHelperTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
import Testing

@testable import FirezoneKit

@Suite("Bundle helper")
struct BundleHelperTests {
  @Test("A bundle is replaced once another build is on disk")
  func isReplaced() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(UUID().uuidString).app")
    defer { try? FileManager.default.removeItem(at: url) }
    let infoPlist = url.appendingPathComponent("Contents/Info.plist")
    try FileManager.default.createDirectory(
      at: infoPlist.deletingLastPathComponent(), withIntermediateDirectories: true)
    func install(build: String) throws {
      try PropertyListEncoder().encode(["CFBundleVersion": build]).write(to: infoPlist)
    }

    try install(build: "1")
    let running = try #require(Bundle(url: url))
    #expect(running.infoDictionary?["CFBundleVersion"] as? String == "1")
    #expect(!BundleHelper.isReplaced(running))

    try Data().write(to: infoPlist)
    #expect(!BundleHelper.isReplaced(running))

    try install(build: "2")
    #expect(BundleHelper.isReplaced(running))
  }
}
