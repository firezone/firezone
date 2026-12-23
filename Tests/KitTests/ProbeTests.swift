@preconcurrency import NetworkExtension
import Testing

@testable import Kit

final class Fake: TunnelProvider {
  let profile: NETunnelProviderProtocol = {
    let profile = NETunnelProviderProtocol()
    profile.serverAddress = "Firezone"
    return profile
  }()
  var isReasserting = false
  var applied: NETunnelNetworkSettings?
  var cancelled = 0
  nonisolated(unsafe) static var deinits = 0

  override var protocolConfiguration: NEVPNProtocol { profile }
  override var reasserting: Bool {
    get { isReasserting }
    set { isReasserting = newValue }
  }
  override func setTunnelNetworkSettings(
    _ settings: NETunnelNetworkSettings?, completionHandler: (@Sendable ((any Error)?) -> Void)?
  ) {
    applied = settings
    completionHandler?(nil)
  }
  override func cancelTunnelWithError(_ error: (any Error)?) { cancelled += 1 }
  deinit { Self.deinits += 1 }
}

/// What the extension's own class would look like, created without arguments.
@objc(Principal) final class Principal: TunnelProvider {
  override init() { super.init(dependency: "from the extension") }
}

func say(_ text: String) { FileHandle.standardError.write(Data("PROBE \(text)\n".utf8)) }

@Suite(.serialized) struct ProbeTests {
  @Test func bareInit() { say("bareInit: \(NEPacketTunnelProvider())") }

  @Test func lifecycle() async throws {
    let provider = Fake(dependency: "fake")
    // Called through Apple's type, as the system would.
    let system: NEPacketTunnelProvider = provider
    let error = await withCheckedContinuation { done in
      system.startTunnel(options: nil) { done.resume(returning: $0.map { "\($0)" }) }
    }
    #expect(error == nil)
    #expect(provider.applied?.tunnelRemoteAddress == "Firezone")
    let answer = await withCheckedContinuation { done in
      system.handleAppMessage(Data("hi".utf8)) { done.resume(returning: $0) }
    }
    #expect(answer == Data("true hi".utf8))
    #expect(provider.cancelled == 1)
    await withCheckedContinuation { done in
      system.stopTunnel(with: .userInitiated) { done.resume() }
    }
    #expect(provider.stopReason == .userInitiated)
    say("lifecycle: start error \(String(describing: error)), all overrides reached")
  }

  @Test func manyAndReleased() {
    let before = Fake.deinits
    for _ in 0..<200 { autoreleasepool { _ = Fake(dependency: "x") } }
    say("manyAndReleased: created 200, released \(Fake.deinits - before)")
    #expect(Fake.deinits - before == 200)
  }

  @Test func offMain() async {
    let ok = await Task.detached { Fake(dependency: "x").dependency == "x" }.value
    say("offMain: \(ok)")
  }

  @Test func createdByName() throws {
    let type = try #require(NSClassFromString("Principal") as? NSObject.Type)
    let provider = try #require(type.init() as? TunnelProvider)
    say("createdByName: dependency '\(provider.dependency)'")
    #expect(provider.dependency == "from the extension")
  }

  @Test func start() async {
    say("start: creating")
    let provider = Fake(dependency: "fake")
    say("start: created")
    let system: NEPacketTunnelProvider = provider
    let error = await withCheckedContinuation { done in
      system.startTunnel(options: nil) { say("start: completed"); done.resume(returning: $0 == nil) }
    }
    say("start: returned \(error)")
  }
  @Test func message() async {
    let system: NEPacketTunnelProvider = Fake(dependency: "fake")
    system.handleAppMessage(Data("hi".utf8)) { say("message: \(String(decoding: $0 ?? Data(), as: UTF8.self))") }
    say("message: returned")
  }
  @Test func stop() async {
    let system: NEPacketTunnelProvider = Fake(dependency: "fake")
    system.stopTunnel(with: .userInitiated) { say("stop: completed") }
    say("stop: returned")
  }
  @MainActor @Test func lifecycleOnMain() async throws { try await lifecycle() }

  // Apple's own members, not overridden.
  @Test func realReasserting() {
    let provider = NEPacketTunnelProvider()
    let before = provider.reasserting
    provider.reasserting = true
    say("realReasserting: \(before) -> \(provider.reasserting)")
  }
  @Test func realConfiguration() {
    let value = NEPacketTunnelProvider().value(forKey: "protocolConfiguration")
    say("realConfiguration: \(String(describing: value))")
  }
  @Test func realCancel() {
    NEPacketTunnelProvider().cancelTunnelWithError(nil)
    say("realCancel: returned")
  }
  @Test func realSettings() async throws {
    let provider = NEPacketTunnelProvider()
    provider.setTunnelNetworkSettings(NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "1.1.1.1"))
    { say("realSettings: completed with \(String(describing: $0))") }
    try await Task.sleep(for: .seconds(3))
    say("realSettings: waited 3s")
  }
}
