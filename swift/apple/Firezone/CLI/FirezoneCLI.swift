//
//  FirezoneCLI.swift
//  (c) 2025 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import ArgumentParser
import FirezoneKit
import Foundation
import NetworkExtension

struct FirezoneCLI: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "firezone",
    abstract: "Firezone CLI",
    version: versionString,
    subcommands: [
      Connect.self,
      Disconnect.self,
      SignOut.self,
      Status.self,
      Resources.self,
      InternetResource.self,
      HostCandidates.self,
      Extension.self,
    ]
  )

  @OptionGroup var global: GlobalOptions

  /// `status` is what a bare `firezone` reports, but it is not `defaultSubcommand`.
  /// That routes an unrecognised first argument into `status`, so the error and the
  /// usage line it prints name a command the user never typed.
  @MainActor
  mutating func run() async throws {
    Log.useCLIOutput(debug: global.debug)

    try await Status.report()
  }

  static var versionString: String {
    let version =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
      ?? "unknown"
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    return "\(version) (\(build))"
  }
}

/// The options every subcommand takes.
///
/// `ArgumentParser` has no global arguments, so each subcommand has to declare this
/// for the flag to reach it.
struct GlobalOptions: ParsableArguments {
  @Flag(name: .long, help: "Mirror the internal log to stderr.")
  var debug = false
}

/// Something went wrong at runtime, as opposed to `ValidationError`, which is for a
/// command line we couldn't make sense of. Keeps the exit code off EX_USAGE and stops
/// us printing usage at someone whose arguments were fine.
struct CLIError: Error, LocalizedError {
  let errorDescription: String?

  init(_ message: String) {
    errorDescription = message
  }
}

extension TunnelController {
  /// Loads the tunnel from the VPN configuration that the app or `connect` created.
  static func load() async throws -> TunnelController {
    let factory = NETunnelProviderManagerFactory()
    guard let tunnelController = try await TunnelController.load(using: factory) else {
      throw CLIError("No VPN configuration found")
    }

    return tunnelController
  }

  /// What the tunnel knows about the session, or `nil` when it isn't up to answer.
  ///
  /// An empty hash never matches the snapshot's, so the provider always sends the whole
  /// thing rather than reporting it unchanged.
  func state() async -> Connlib.State? {
    do {
      return try await pollUpdates(currentHash: Data()).state
    } catch {
      Log.debug("Tunnel did not answer the state poll: \(error)")

      return nil
    }
  }
}
