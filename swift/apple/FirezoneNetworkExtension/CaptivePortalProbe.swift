//
//  CaptivePortalProbe.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Foundation
import Network
import os

/// Checks whether a network holds us behind a captive portal.
///
/// Apple has no public API for this, so we fetch the same page the system checks with.
/// The request is bound to the physical interface so it never enters the tunnel, and plain
/// HTTP lets the captive portal answer it with its sign-in page or a redirect.
enum CaptivePortalProbe {
  private static let host: NWEndpoint.Host = "captive.apple.com"
  private static let request = Data(
    """
    GET /hotspot-detect.html HTTP/1.1\r
    Host: captive.apple.com\r
    User-Agent: CaptiveNetworkSupport\r
    Connection: close\r
    \r

    """.utf8)
  private static let successMarker = Data("<TITLE>Success</TITLE>".utf8)
  private static let maxResponseSize = 16 * 1024
  private static let timeout: DispatchTimeInterval = .seconds(5)

  /// Returns `true` only when the network answered with something other than the success page.
  ///
  /// A network that does not answer at all is offline rather than captive.
  static func isCaptive(interface: NWInterface?) async -> Bool {
    let parameters = NWParameters.tcp
    if let interface {
      parameters.requiredInterface = interface
    }

    let connection = NWConnection(host: host, port: .http, using: parameters)
    guard let response = await fetch(connection), !response.isEmpty else { return false }

    return !response.contains(successMarker)
  }

  private static func fetch(_ connection: NWConnection) async -> Data? {
    let queue = DispatchQueue(label: "dev.firezone.captive-portal-probe")
    let finished = OSAllocatedUnfairLock(initialState: false)

    return await withCheckedContinuation { continuation in
      @Sendable func finish(_ result: Data?) {
        let alreadyFinished = finished.withLock { done in
          defer { done = true }
          return done
        }
        guard !alreadyFinished else { return }

        connection.cancel()
        continuation.resume(returning: result)
      }

      @Sendable func receive(_ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: maxResponseSize) {
          data, _, isComplete, error in
          var buffer = buffer
          if let data {
            buffer.append(data)
          }

          if isComplete || error != nil || buffer.count >= maxResponseSize {
            finish(buffer)
          } else {
            receive(buffer)
          }
        }
      }

      connection.stateUpdateHandler = { state in
        switch state {
        case .ready:
          connection.send(
            content: request,
            completion: .contentProcessed { error in
              if error != nil {
                finish(nil)
              } else {
                receive(Data())
              }
            })
        case .failed, .cancelled:
          finish(nil)
        case .waiting:
          // The interface has no route to the host, so there is nothing to sign in to either.
          finish(nil)
        default:
          break
        }
      }

      queue.asyncAfter(deadline: .now() + timeout) { finish(nil) }
      connection.start(queue: queue)
    }
  }
}
