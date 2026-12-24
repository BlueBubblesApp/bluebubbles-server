//  RegistryInvariantTests
//  After every operation, the registry holds an instance exactly when its state says one is up
//  or on its way, and every instance it let go of has been stopped.
//
//  One service is driven through every path the registry has (a start, a restart, a stop, a
//  start that throws and is retried, one that runs out of attempts and is given up on, a
//  canceled start, a liveness revival, a stop during a retry's wait, a switch turned off and
//  on, a shutdown) and the same check runs after each. The check compares the registry with
//  what the service ITSELF saw, through a ledger the registry cannot write: an instance whose
//  last call was a returned `start()` and that the registry no longer holds is one nothing
//  will ever stop, and an instance the registry calls running whose start never returned is a
//  service reported up that is not.

import BBCore
import BBSettings
import BBTestCore
import Foundation
import Testing

@testable import BBServiceKit

/// What each instance was asked to do, in order, keyed by the instance.
actor InstanceLedger {
  enum Call: Equatable { case start, started, threw, stop }

  private(set) var calls: [ObjectIdentifier: [Call]] = [:]
  private var order: [ObjectIdentifier] = []

  func record(_ call: Call, for instance: ObjectIdentifier) {
    if calls[instance] == nil { order.append(instance) }
    calls[instance, default: []].append(call)
  }

  func last(_ instance: ObjectIdentifier) -> Call? { calls[instance]?.last }
  func instances() -> [ObjectIdentifier] { order }
}

/// What the next start does, and whether a running instance's own work is still going.
actor InvariantScript {
  enum Plan { case succeed, fail, cancel }
  private var upcoming: [Plan] = []
  private(set) var alive = true

  func next() -> Plan { upcoming.isEmpty ? .succeed : upcoming.removeFirst() }
  func plan(_ plans: [Plan]) { upcoming = plans }
  func setAlive(_ alive: Bool) { self.alive = alive }
}

struct InvariantHost: Sendable {
  let ledger = InstanceLedger()
  let script = InvariantScript()
}

actor InvariantService: Service {
  typealias Host = InvariantHost
  struct Failure: Error {}

  static var manifest: ServiceManifest { .minimal(id: "invariant") }
  static var restartPolicy: RestartPolicy {
    .backoff(base: .milliseconds(10), max: .milliseconds(10), attempts: 3)
  }

  private let host: InvariantHost
  private var up = false
  init(host: InvariantHost) { self.host = host }

  private var identity: ObjectIdentifier { ObjectIdentifier(self) }

  func start() async throws {
    await host.ledger.record(.start, for: identity)
    switch await host.script.next() {
    case .succeed:
      up = true
      await host.ledger.record(.started, for: identity)
    case .fail:
      await host.ledger.record(.threw, for: identity)
      throw Failure()
    case .cancel:
      await host.ledger.record(.threw, for: identity)
      throw CancellationError()
    }
  }

  func stop() async {
    up = false
    await host.ledger.record(.stop, for: identity)
  }

  var health: ServiceHealth { get async { up ? .running : .stopped } }
  var isAlive: Bool { get async { await host.script.alive } }
}

@Suite("The registry agrees with what its services saw", .serialized)
struct RegistryInvariantTests {

  private let id = InvariantService.id

  /// The check, run once nothing is in flight in the lane.
  private func check(
    _ registry: ServiceRegistry<InvariantHost>, _ host: InvariantHost, after step: String
  ) async throws {
    await registry.settled()
    #expect(await registry.invariantViolations() == [], "after \(step)")

    let machine = try #require(await registry.machine(id))
    let held = machine.instance.map { ObjectIdentifier($0) }

    for instance in await host.ledger.instances() where instance != held {
      // Let go of, so stopped after its last start.
      let last = await host.ledger.last(instance)
      #expect(
        last == .stop,
        "after \(step): a dropped instance was left at \(String(describing: last))")
    }

    let health = await registry.health()[id]
    if let held {
      switch machine.phase {
      case .running:
        #expect(await host.ledger.last(held) == .started, "after \(step): running, not up")
        #expect(health == .running, "after \(step)")
      case .awaitingRetry:
        #expect(await host.ledger.last(held) == .stop, "after \(step): retry over a live start")
      default:
        Issue.record("after \(step): holding an instance in \(machine.phase) with nothing running")
      }
    } else {
      #expect(health != .running, "after \(step): reported running with no instance")
    }
  }

  @Test("Every operation leaves the registry and its service in agreement")
  func everyOperation() async throws {
    let host = InvariantHost()
    let clock = TestClock()
    let switchedOn = Locked(true)
    let registry = ServiceRegistry(
      host: host,
      enablementCheck: { _ in switchedOn.withLock { $0 } },
      enablementSettings: ["integration_switch"],
      clock: clock)
    await registry.register(InvariantService.self)

    try await registry.startAll()
    try await check(registry, host, after: "startAll")

    await registry.restart(id)
    try await check(registry, host, after: "a restart")

    await registry.stop(id)
    try await check(registry, host, after: "a stop")
    #expect(await registry.machine(id)?.phase == .stopped)

    await registry.start(id)
    try await check(registry, host, after: "a start")

    // A start that throws once: undone, held for the retry, then retried on the clock.
    await host.script.plan([.fail])
    await registry.restart(id)
    try await check(registry, host, after: "a start that threw")
    try await clock.waitForSleepers(1)
    clock.advance(by: .milliseconds(10))
    try await waitUntil("the retry to bring it up") { await !registry.isSupervising(id) }
    try await check(registry, host, after: "the retry")

    // Out of attempts: given up on, and a later start tries again.
    await host.script.plan([.fail, .fail, .fail])
    await registry.restart(id)
    for _ in 1...2 {
      try await clock.waitForSleepers(1)
      clock.advance(by: .milliseconds(10))
    }
    try await waitUntil("the registry to give up") { await !registry.isSupervising(id) }
    try await check(registry, host, after: "giving up")
    guard case .gaveUp? = await registry.machine(id)?.phase else {
      Issue.record("not given up on")
      return
    }
    await registry.start(id)
    try await check(registry, host, after: "a start after giving up")

    // A canceled start: undone and dropped, not retried.
    await host.script.plan([.cancel])
    await registry.restart(id)
    try await check(registry, host, after: "a canceled start")
    #expect(clock.sleeperCount == 0)
    await registry.start(id)
    try await check(registry, host, after: "a start after a canceled one")

    // A service whose own work ended, revived by the poll.
    await host.script.setAlive(false)
    await registry.checkLiveness()
    await host.script.setAlive(true)
    try await check(registry, host, after: "a revival")

    // A stop while a retry waits: the wait ends and nothing more is attempted.
    await host.script.plan([.fail])
    await registry.restart(id)
    try await clock.waitForSleepers(1)
    await registry.stop(id)
    try await check(registry, host, after: "a stop during a retry's wait")
    #expect(clock.sleeperCount == 0)

    // Switched off and on again.
    await registry.start(id)
    switchedOn.withLock { $0 = false }
    await registry.apply(SettingsChange(changedKeys: ["integration_switch"]))
    try await check(registry, host, after: "switching it off")
    #expect(await registry.machine(id)?.phase == .off(.switchedOff))
    switchedOn.withLock { $0 = true }
    await registry.apply(SettingsChange(changedKeys: ["integration_switch"]))
    try await check(registry, host, after: "switching it on")

    await registry.stopAll()
    try await check(registry, host, after: "stopAll")
  }
}
