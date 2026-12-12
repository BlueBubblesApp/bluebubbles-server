//  BindAddressFollowTests
//  A listener set to an interface follows its address; one set to an address does not move.
//
//  Turning Wi-Fi off and on can move its lease to another address, and a listener pinned to
//  the old address can never bind again. The picker stores the interface instead, and these
//  pin what follows from that:
//
//  - which network changes restart the listener (`HTTPService.recovery(for:…)`), and which
//    transitions act on that answer (`NetworkRecoveryService.recoveries(actedOnFor:)`): a
//    route change that keeps the network up restarts only a follow, so a Mac on Ethernet
//    whose Wi-Fi gets a new lease is not left waiting for a network return that never comes;
//  - that a start with no address WAITS, alive and saying so, rather than throwing until the
//    registry gives up;
//  - that the Local Network method publishes the interface's current address, and falls
//    back to the automatic one rather than publishing an address that is gone.
//
//  Addresses are from the documentation ranges.

import BBBuiltIns
import BBCore
import BBHTTPAPI
import BBHostInfo
import BBServiceKit
import BBSettings
import BBSystem
import BBTestHTTP
import Foundation
import Logging
import Testing

@testable import BBHandlers
@testable import BlueBubblesServerCore

@Suite("Bind address follows its interface")
struct BindAddressFollowTests {

  // MARK: - What a network change does to the listener

  @Test("An interface whose lease moved restarts the listener onto the new address")
  func movedLeaseFollows() {
    #expect(
      HTTPService.recovery(
        for: .interface("en0"), bound: "192.0.2.10", isListening: true,
        resolvedNow: "192.0.2.77") == .restartToFollowAddress)
  }

  @Test("An interface still on the address it was bound to is left alone")
  func unmovedLeaseIsLeftAlone() {
    #expect(
      HTTPService.recovery(
        for: .interface("en0"), bound: "192.0.2.10", isListening: true,
        resolvedNow: "192.0.2.10") == .none)
  }

  /// A restart could bind nothing, and the change that gives the interface an address is the
  /// cue. Restarting here would throw until the registry gave up, and a given-up service
  /// waits for a whole network return, which a Mac on Ethernet never sees.
  @Test("An interface with no address at all is left alone until it has one")
  func interfaceWithoutAnAddressWaits() {
    #expect(
      HTTPService.recovery(
        for: .interface("en0"), bound: "192.0.2.10", isListening: true, resolvedNow: nil)
        == .none)
    #expect(
      HTTPService.recovery(
        for: .interface("en0"), bound: nil, isListening: false, resolvedNow: nil) == .none)
  }

  @Test("A listener waiting for its interface starts once the interface has an address")
  func waitingInterfaceStarts() {
    #expect(
      HTTPService.recovery(
        for: .interface("en0"), bound: nil, isListening: false, resolvedNow: "192.0.2.77")
        == .restartToFollowAddress)
  }

  @Test("An address is never moved, and is listened on again once this Mac has it back")
  func addressIsHeld() {
    #expect(
      HTTPService.recovery(
        for: .address("192.0.2.10"), bound: "192.0.2.10", isListening: true,
        resolvedNow: "192.0.2.10") == .none)
    #expect(
      HTTPService.recovery(
        for: .address("192.0.2.10"), bound: nil, isListening: false, resolvedNow: nil) == .none)
    #expect(
      HTTPService.recovery(
        for: .address("192.0.2.10"), bound: nil, isListening: false,
        resolvedNow: "192.0.2.10") == .restartToFollowAddress)
  }

  @Test("Every interface and loopback cannot move; a dead listener waits for a return")
  func wildcardsWaitForAReturn() {
    for selection in [AddressSelection.everyInterface("0.0.0.0"), .loopback("127.0.0.1")] {
      #expect(
        HTTPService.recovery(
          for: selection, bound: "0.0.0.0", isListening: true, resolvedNow: "0.0.0.0") == .none)
      #expect(
        HTTPService.recovery(
          for: selection, bound: nil, isListening: false, resolvedNow: "0.0.0.0")
          == .restartWhenNetworkReturns)
    }
  }

  // MARK: - Which transitions act on which answer

  private static let path = NetworkPath(
    isSatisfied: true, interfaces: ["en0"], localAddresses: ["192.0.2.77"])

  @Test("A route change acts only on a follow; a return acts on both; a loss on neither")
  func transitionsActOn() {
    #expect(
      NetworkRecoveryService.recoveries(actedOnFor: .changed(Self.path))
        == [.restartToFollowAddress])
    #expect(
      NetworkRecoveryService.recoveries(actedOnFor: .becameAvailable(Self.path))
        == [.restartWhenNetworkReturns, .restartToFollowAddress])
    #expect(
      NetworkRecoveryService.recoveries(actedOnFor: .becameUnavailable(.unavailable)) == nil)
  }

  private actor RecordingDriver: ServiceRecoveryDriving {
    private let table: [ServiceIdentifier: ServiceRecovery]
    private(set) var restarted: [ServiceIdentifier] = []

    init(_ table: [ServiceIdentifier: ServiceRecovery]) { self.table = table }
    func serviceRecovery() async -> [ServiceIdentifier: ServiceRecovery] { table }
    func restartService(_ id: ServiceIdentifier) async { restarted.append(id) }
  }

  @Test("A new lease with the network up restarts the listener, and nothing merely broken")
  func routeChangeRestartsOnlyTheFollow() async {
    let http = BuiltInManifests.ID.http
    let broken = ServiceIdentifier("app.bluebubbles.test.broken")
    let driver = RecordingDriver([
      http: .restartToFollowAddress, broken: .restartWhenNetworkReturns,
    ])
    let service = NetworkRecoveryService(
      observer: NetworkPathObserver { AsyncStream { $0.finish() } },
      driver: driver, logger: Logger(label: "test"), floor: .zero,
      now: { ContinuousClock.now })

    await service.handle(.changed(Self.path))

    #expect(await driver.restarted == [http])
  }

  // MARK: - A start with no address waits

  @Test("A start whose interface has no address waits: alive, failed, alerted, and not retried")
  func startWaitsForTheInterface() async throws {
    let context = try await AppContextFixture.make()
    try await context.settings.set(Settings.bindAddress, to: "en9")
    let interfaces = Locked<[(name: String, address: String)]>([
      (name: "en0", address: "192.0.2.10")
    ])
    let service = HTTPService(
      host: HTTPServiceHost(
        context, handlers: TestHTTPServer.registry(), networkInterfaces: { interfaces.value }))

    try await service.start()

    #expect(await service.health == .failed(reason: "waiting for its network to have an address"))
    // Alive, so the liveness poll does not revive it into the same wait.
    #expect(await service.isAlive)
    #expect(await service.recovery == .none)
    #expect(
      await context.alerts.all().contains { $0.dedupeKey == .httpBindAddressMissing },
      "a listener that is not up says why")

    // The interface gets an address: the next network change starts the listener.
    interfaces.withLock { $0.append((name: "en9", address: "192.0.2.77")) }
    #expect(await service.recovery == .restartToFollowAddress)
    await service.stop()
  }

  // MARK: - What the Local Network method publishes

  @Test("The Local Network method publishes the interface's current address")
  func lanPublishesTheInterfacesAddress() {
    let moved: [(name: String, address: String)] = [(name: "en0", address: "192.0.2.77")]
    #expect(
      LANMethod.publishedAddress(
        for: .interface("en0"), interfaces: moved, automatic: "198.51.100.1") == "192.0.2.77")
  }

  @Test("An interface with no address, or an address that is gone, publishes the automatic one")
  func lanFallsBackRatherThanPublishingAGhost() {
    let interfaces: [(name: String, address: String)] = [(name: "en1", address: "198.51.100.1")]
    #expect(
      LANMethod.publishedAddress(
        for: .interface("en0"), interfaces: interfaces, automatic: "198.51.100.1")
        == "198.51.100.1")
    #expect(
      LANMethod.publishedAddress(
        for: .address("192.0.2.10"), interfaces: interfaces, automatic: "198.51.100.1")
        == "198.51.100.1")
  }

  @Test("Automatic, a wildcard or loopback all publish the automatic address")
  func lanNonSpecificIsAutomatic() {
    for stored in ["", "0.0.0.0", "127.0.0.1"] {
      #expect(
        LANMethod.publishedAddress(
          for: AddressSelection(stored: stored), interfaces: [], automatic: "198.51.100.1")
          == "198.51.100.1")
    }
  }
}
