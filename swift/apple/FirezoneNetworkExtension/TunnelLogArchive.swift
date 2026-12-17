//
//  TunnelLogArchive.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import FirezoneKit
import Foundation

#if os(macOS)
  /// The sandboxed app cannot read the system extension's log directory, so it
  /// passes a file for the extension to write the archive into.
  enum TunnelLogArchive {
    static func write(to file: FileHandle) throws {
      guard let source = SharedAccess.logFolderURL else { throw CocoaError(.fileNoSuchFile) }
      let archive = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).zip")
      defer { try? FileManager.default.removeItem(at: archive) }
      try ZipService.createZip(source: source, to: archive)

      let reader = try FileHandle(forReadingFrom: archive)
      while let data = try reader.read(upToCount: 1024 * 1024), !data.isEmpty {
        try file.write(contentsOf: data)
      }
    }
  }
#endif
