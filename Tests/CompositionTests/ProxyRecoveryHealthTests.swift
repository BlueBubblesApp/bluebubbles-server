//  ProxyRecoveryHealthTests
//  What a dropped tunnel shows, and what brings it back.
//
//  The scenario: the Mac loses its network, or the lid closes, and ngrok, cloudflared or zrok
//  loses its tunnel. When the network comes back the tunnel has to come back with it.
//
//  Two answers were tried before this one. A dropped tunnel that reported `.inactive` was
//  skipped by `NetworkRecoveryService`, which leaves alone what a person switched off, and
//  stayed down until somebody restarted the server. Reporting it `.failed` so the recovery
//  pass would restart it fixed that and broke something else: the restart landed on a tunnel
//  that was already reconnecting, and tore the reconnect down.
//
//  So the two are separate now. `health` is what the connection row reads, and says "not
//  connected"; `recovery` is what a returning network acts on, and a connection method answers
//  `.none` because its supervisor follows the network itself. These tests pin both halves,
//  and the half that must not be retried at all: a sign-in that has not been completed is not
//  something a returning network repairs.

import BBBuiltIns
import BBCore
import BBProxy
import BBServiceKit
import BBSystem
import BBTestCore
import Foundation
import Testing

@testable import BlueBubblesServerCore

/// Connects, and can drop the tunnel afterwards the way a network outage does.
private actor DroppingProvider: ProxyProviding {
  nonisolated let identifier = ServiceIdentifier("app.test.proxy.dropping")
  private(set) var currentAddress: String?
  private var observer: ProxyObserver?
  private(set) var connects = 0
  private(set) var disconnects = 0

  func observe(_ observer: ProxyObserver) async { self.observer = observer }

  func connect() async throws -> String {
    connects += 1
    currentAddress = "https://example.test"
    return "https://example.test"
  }

  func disconnect() async {
    disconnects += 1
    currentAddress = nil
  }

  /// What the network going away looks like from inside a provider: the address is gone and
  /// the observer is told. Nothing throws, which is the whole difficulty.
  func drop(reason: String = "The connection was lost.") async {
    currentAddress = nil
    await observer?.disconnected(reason)
  }
}

/// Never connects, because it is waiting for the user to finish signing in.
private actor SignInPendingProvider: ProxyProviding {
  nonisolated let identifier = ServiceIdentifier("app.test.proxy.signin")
  private(set) var currentAddress: String?
  func connect() async throws -> String { throw ProxyError.pending(reason: "signing in") }
  func disconnect() async { currentAddress = nil }
}

/// A minute between attempts, and no floor, so a returning network is the only thing that can
/// bring a reconnect forward inside a test.
private let slowPace = ProxyRetryPace(
  fast: [.seconds(60)], steady: .seconds(60), networkReturnFloor: .zero)

private enum DroppingMethod: ProxyMethod {
  static let provider = DroppingProvider()
  static var manifest: ServiceManifest { BuiltInManifests.tailscale }
  typealias Fields = TailscaleFields
  static var retryPace: ProxyRetryPace { slowPace }
  static func makeProvider(_ host: ProxyHost<Fields>) async -> ProxyStart { .ready(provider) }
}

private enum ReturningMethod: ProxyMethod {
  static let provider = DroppingProvider()
  static var manifest: ServiceManifest { BuiltInManifests.tailscale }
  typealias Fields = TailscaleFields
  static var retryPace: ProxyRetryPace { slowPace }
  static func makeProvider(_ host: ProxyHost<Fields>) async -> ProxyStart { .ready(provider) }
}

private enum SignInMethod: ProxyMethod {
  static var manifest: ServiceManifest { BuiltInManifests.tailscale }
  typealias Fields = TailscaleFields
  static func makeProvider(_ host: ProxyHost<Fields>) async -> ProxyStart {
    .ready(SignInPendingProvider())
  }
}

@Suite("Proxy health and network recovery")
struct ProxyRecoveryHealthTests {

  private static func path() -> NetworkPath {
    NetworkPath(isSatisfied: true, interfaces: ["en0"], localAddresses: [])
  }

  @Test("A tunnel that dropped shows not connected, and asks a returning network for nothing")
  func droppedTunnelIsDisplayOnly() async throws {
    let clock = TestClock()
    let parts = try await ServiceHostFixture.make()
    let service = ProxyService<DroppingMethod>(host: ProxyServiceHost(parts), clock: clock)
    try await service.start()
    #expect(await service.health == .running)

    await DroppingMethod.provider.drop()

    #expect(await service.health == .failed(reason: .notConnected))
    #expect(
      await service.recovery == .none,
      "a restart on a network return tears down the reconnect the supervisor is running")
    await service.stop()
  }

  /// The other half: a returning network must not retry what only a person can fix.
  @Test("A tunnel waiting on a sign-in is waiting on a person, and is not retried")
  func pendingSignInIsWaiting() async throws {
    let clock = TestClock()
    let service = ProxyService<SignInMethod>(
      host: ProxyServiceHost(try await ServiceHostFixture.make()), clock: clock)
    try await service.start()

    #expect(await service.health == .waiting(reason: "signing in", on: .person))
    await service.networkSettled(.becameAvailable(Self.path()))
    #expect(clock.sleeperCount == 0)
    #expect(await service.health == .waiting(reason: "signing in", on: .person))
    await service.stop()
  }

  /// End to end, through the service: the shape of the user's outage.
  @Test("After a drop, a network return reconnects at once, without waiting out the pace")
  func networkReturnReconnects() async throws {
    let clock = TestClock()
    let parts = try await ServiceHostFixture.make()
    let service = ProxyService<ReturningMethod>(host: ProxyServiceHost(parts), clock: clock)
    try await service.start()
    await ReturningMethod.provider.drop()
    // Waiting out a minute that the test never moves.
    try await clock.waitForSleepers(1)

    await service.networkSettled(.becameAvailable(Self.path()))

    try await waitUntil("the tunnel back") { await service.health == .running }
    #expect(await ReturningMethod.provider.connects == 2)
    await service.stop()
  }
}
