//
//  TunnelLogArchive.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import FirezoneKit
import Foundation

/// The sandboxed app cannot read the system extension's log directory.
/// Each connection reads its own archive one chunk at a time.
final class TunnelLogArchive {
  private let file: FileHandle

  init(source: URL) throws {
    let archive = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).zip")
    // The open descriptor keeps the contents alive until the connection drops its cursor.
    defer { try? FileManager.default.removeItem(at: archive) }
    try ZipService.createZip(source: source, to: archive)
    file = try FileHandle(forReadingFrom: archive)
  }

  func readChunk() throws -> LogChunk {
    let size = 1024 * 1024
    // An exact multiple of the chunk size ends with an empty final reply.
    let data = try file.read(upToCount: size) ?? Data()
    return LogChunk(done: data.count < size, data: data)
  }
}
