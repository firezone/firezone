//
//  ConnlibError.swift
//  © 2025 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation

extension Connlib {
  public enum Error: Swift.Error, LocalizedError {
    case sessionExpired(String, id: String = UUID().uuidString)
    case disconnected(String, id: String = UUID().uuidString)

    public enum Code: Int {
      case sessionExpired = 0
      case disconnected = 1
    }

    public var errorDescription: String? { reason }

    public var code: Code {
      switch self {
      case .sessionExpired:
        return .sessionExpired
      case .disconnected:
        return .disconnected
      }
    }

    private var reason: String {
      switch self {
      case .sessionExpired(let reason, _), .disconnected(let reason, _):
        return reason
      }
    }
  }
}

extension Connlib.Error: CustomNSError {
  public static var errorDomain: String {
    return "FirezoneKit.ConnlibError"
  }

  public var errorCode: Int { code.rawValue }

  public var errorUserInfo: [String: Any] {
    switch self {
    case .sessionExpired(let reason, let id), .disconnected(let reason, let id):
      return [
        NSLocalizedDescriptionKey: reason,
        "reason": reason,
        "id": id,
      ]
    }
  }
}
