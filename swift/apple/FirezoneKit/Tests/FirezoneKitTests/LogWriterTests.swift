//
//  LogWriterTests.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
import OSLog
import Testing

@testable import FirezoneKit

@Suite("LogWriter Tests")
struct LogWriterTests {

  @Test("LogWriter doesn't crash when file descriptor is closed between writes")
  func doesntCrashWhenFdClosedBetweenWrites() {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)

    defer { try? FileManager.default.removeItem(at: tempDir) }

    let logger = Logger(subsystem: "dev.firezone.firezone", category: "test")
    guard let writer = LogWriter(folderURL: tempDir, logger: logger) else {
      Issue.record("Failed to create LogWriter")
      return
    }

    writer.write(severity: .info, message: "before")
    writer.workQueue.sync { try? writer.ensureFileExists()?.close() }
    writer.write(severity: .info, message: "after")

    // Waits for the last write.
    writer.workQueue.sync {}
  }
}
