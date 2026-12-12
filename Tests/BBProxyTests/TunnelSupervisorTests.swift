//  TunnelSupervisorTests
//  The supervisor carrying out the machine: real tasks and real providers, on a test clock.
//
//  `TunnelMachineTests` pins each decision. These pin that the decisions reach the provider in
//  the right order: that a returning network does not disconnect a tunnel mid-reconnect, that a
//  provider replaced by a restart cannot knock over its successor, that a stop ends a wait and
//  a connect in flight, and that a session restart waiting for idle is stopped rather than left
//  to reconnect a tunnel nothing owns. Every wait is on `TestClock`, moved by hand.

import BBCore
import BBProxy
import BBServiceKit
import BBTestCore
import Foundation
import Testing

/// A provider whose connects follow a script, and which can drop or publish on demand.
private actor ScriptedProvider: ProxyProviding {
  enum Step { case connects, fails, pending, blocks }

  nonisolated let identifier = ServiceIdentifier("app.test.proxy.scripted")
  nonisolated let requiresRefresh: Bool
  private(set) var currentAddress: String?
  private var observer: ProxyObserver?
  private var steps: [Step]
  private(set) var connects = 0
  private(set) var disconnects = 0
  private var blocked: CheckedContinuation<Void, Never>?

  init(_ steps: [Step], requiresRefresh: Bool = false) {
    self.steps = steps
    self.requiresRefresh = requiresRefresh
  }

  func observe(_ observer: ProxyObserver) async { self.observer = observer }

  func connect() async throws -> String {
    connects += 1
    let step = steps.count > 1 ? steps.removeFirst() : steps[0]
    switch step {
    case .connects:
      currentAddress = "https://tunnel.example.test"
      return "https://tunnel.example.test"
    case .fails:
      throw ProxyError.tunnelFailed(reason: "the tunnel could not be opened")
    case .pending:
      throw ProxyError.pending(reason: "signing in")
    case .blocks:
      // Held until `disconnect` releases it, as a daemon waiting for its readiness line is.
      await withCheckedContinuation { blocked = $0 }
      throw ProxyError.tunnelFailed(reason: "stopped while connecting")
    }
  }

  func disconnect() async {
    disconnects += 1
    currentAddress = nil
    blocked?.resume()
    blocked = nil
  }

  var isBlocked: Bool { blocked != nil }

  func drop() async {
    currentAddress = nil
    await observer?.disconnected("The tunnel exited.")
  }

  func publish(_ address: String) async {
    currentAddress = address
    await observer?.addressChanged(address)
  }
}

/// What the supervisor reported.
private actor Reported {
  private(set) var addresses: [String] = []
  private(set) var stillDown: [String] = []
  func address(_ address: String) { addresses.append(address) }
  func down(_ detail: String) { stillDown.append(detail) }
}

/// Hands out providers in order, the last repeating, and counts the builds.
private actor Builds {
  private var attempts: [TunnelAttempt]
  private(set) var count = 0

  init(_ attempts: [TunnelAttempt]) { self.attempts = attempts }

  func next() -> TunnelAttempt {
    count += 1
    return attempts.count > 1 ? attempts.removeFirst() : attempts[0]
  }
}

@Suite("Tunnel supervisor", .timeLimit(.minutes(1)))
struct TunnelSupervisorTests {

  private static let pace = ProxyRetryPace(
    fast: [.seconds(5), .seconds(10)], steady: .seconds(300), settledAfter: .seconds(60),
    networkReturnFloor: .seconds(5))

  private func supervisor(
    clock: TestClock, reported: Reported, refresh: RefreshPolicy = .default,
    lastConnectionAt: @escaping @Sendable () async -> Date? = { nil }
  ) -> TunnelSupervisor {
    TunnelSupervisor(
      identifier: ServiceIdentifier("app.test.proxy.scripted"),
      pace: Self.pace,
      refresh: refresh,
      clock: clock,
      lastConnectionAt: lastConnectionAt,
      reports: TunnelReports(
        addressChanged: { await reported.address($0) },
        stillDown: { await reported.down($0) }))
  }

  private func start(_ supervisor: TunnelSupervisor, _ builds: Builds) async {
    await supervisor.start { await builds.next() }
  }

  // MARK: - Drops and the network

  /// The interleaving the audit found: a tunnel dropped and its reconnect is in flight when
  /// the network returns. A restart from outside tore that reconnect down and began another.
  @Test("A returning network leaves a reconnect in flight alone")
  func networkReturnDuringReconnect() async throws {
    let clock = TestClock()
    let reported = Reported()
    let provider = ScriptedProvider([.connects, .blocks, .connects])
    let builds = Builds([.ready(provider)])
    let supervisor = supervisor(clock: clock, reported: reported)
    await start(supervisor, builds)
    #expect(await supervisor.state == .connected)

    await provider.drop()
    try await clock.waitForSleepers(1)
    clock.advance(by: .seconds(5))
    try await waitUntil("the reconnect to be connecting") { await provider.isBlocked }
    let disconnectsBefore = await provider.disconnects

    await supervisor.networkReturned()

    #expect(await provider.isBlocked, "the reconnect in flight was torn down")
    #expect(await provider.disconnects == disconnectsBefore)
    #expect(await builds.count == 2)
    await supervisor.stop()
  }

  /// A link that flaps reports a return every few seconds. Each acted on at once would retry
  /// the provider as fast as the link flaps.
  @Test("A network return inside the floor does not bring the attempt forward")
  func networkReturnInsideTheFloor() async throws {
    let clock = TestClock()
    let reported = Reported()
    let builds = Builds([
      .providerUnavailable(reason: "down", detail: "The provider is down."),
      .ready(ScriptedProvider([.connects])),
    ])
    let supervisor = supervisor(clock: clock, reported: reported)
    await start(supervisor, builds)
    #expect(
      await supervisor.state
        == .providerDown(.init(reason: "down", detail: "The provider is down.")))
    try await clock.waitForSleepers(1)

    clock.advance(by: .seconds(1))
    await supervisor.networkReturned()
    #expect(await builds.count == 1, "a return inside the floor attempted at once")

    clock.advance(by: .seconds(4))
    try await waitUntil("connected") { await supervisor.state == .connected }
    #expect(await builds.count == 2)
    await supervisor.stop()
  }

  @Test("A network return past the floor attempts at once")
  func networkReturnAttemptsAtOnce() async throws {
    let clock = TestClock()
    let reported = Reported()
    let builds = Builds([
      .providerUnavailable(reason: "down", detail: "The provider is down."),
      .providerUnavailable(reason: "down", detail: "The provider is down."),
      .ready(ScriptedProvider([.connects])),
    ])
    let supervisor = supervisor(clock: clock, reported: reported)
    await start(supervisor, builds)
    try await clock.waitForSleepers(1)
    clock.advance(by: .seconds(5))
    // The second attempt fails too, and waits ten seconds.
    try await waitUntil("the second wait") { await builds.count == 2 && clock.sleeperCount == 1 }
    clock.advance(by: .seconds(6))
    try await clock.waitForSleepers(1)

    await supervisor.networkReturned()

    try await waitUntil("connected") { await supervisor.state == .connected }
    #expect(await builds.count == 3)
    await supervisor.stop()
  }

  @Test("A drop is reconnected after the pace's first wait, with a new provider")
  func dropReconnects() async throws {
    let clock = TestClock()
    let reported = Reported()
    let first = ScriptedProvider([.connects])
    let second = ScriptedProvider([.connects])
    let builds = Builds([.ready(first), .ready(second)])
    let supervisor = supervisor(clock: clock, reported: reported)
    await start(supervisor, builds)

    await first.drop()
    #expect(
      await supervisor.state
        == .reconnecting(
          .init(reason: .notConnected, detail: "The tunnel exited.")))
    try await clock.waitForSleepers(1)
    #expect(clock.waits.last == .seconds(5))
    clock.advance(by: .seconds(5))

    try await waitUntil("reconnected") { await supervisor.state == .connected }
    #expect(await first.disconnects == 1, "the dead provider was not torn down")
    #expect(await reported.addresses.count == 2)
    await supervisor.stop()
  }

  /// A provider replaced by a restart can still report on its way out. Acted on, its drop
  /// would knock over the provider that replaced it.
  @Test("A replaced provider's drop is ignored")
  func staleDropIsIgnored() async throws {
    let clock = TestClock()
    let reported = Reported()
    let first = ScriptedProvider([.connects])
    let second = ScriptedProvider([.connects])
    let builds = Builds([.ready(first), .ready(second)])
    let supervisor = supervisor(clock: clock, reported: reported)
    await start(supervisor, builds)

    await supervisor.programReplaced()
    try await waitUntil("the restart to connect") { await second.connects == 1 }
    try await waitUntil("connected") { await supervisor.state == .connected }

    await first.drop()
    await first.publish("https://stale.example.test")

    #expect(await supervisor.state == .connected)
    #expect(await reported.addresses == Array(repeating: "https://tunnel.example.test", count: 2))
    #expect(clock.sleeperCount == 0, "a stale drop scheduled a reconnect")
    await supervisor.stop()
  }

  // MARK: - The one notice

  @Test("An outage past the fast retries is told once, and the address withdraws nothing twice")
  func stillDownOnce() async throws {
    let clock = TestClock()
    let reported = Reported()
    let builds = Builds([.providerUnavailable(reason: "down", detail: "The provider is down.")])
    let supervisor = supervisor(clock: clock, reported: reported)
    await start(supervisor, builds)

    for _ in 0..<5 {
      try await clock.waitForSleepers(1)
      let before = await builds.count
      clock.advance(by: .seconds(300))
      try await waitUntil("the next attempt") { await builds.count == before + 1 }
    }
    try await clock.waitForSleepers(1)
    #expect(await reported.stillDown == ["The provider is down."])
    #expect(clock.waits == [.seconds(5), .seconds(10)] + Array(repeating: .seconds(300), count: 4))
    await supervisor.stop()
  }

  // MARK: - Stopping

  @Test("Stopping ends a wait, and nothing is attempted after it")
  func stopEndsAWait() async throws {
    let clock = TestClock()
    let reported = Reported()
    let builds = Builds([.providerUnavailable(reason: "down", detail: "The provider is down.")])
    let supervisor = supervisor(clock: clock, reported: reported)
    await start(supervisor, builds)
    try await clock.waitForSleepers(1)

    await supervisor.stop()
    clock.advance(by: .seconds(600))

    #expect(clock.sleeperCount == 0)
    #expect(await builds.count == 1)
    #expect(await supervisor.state == .stopped)
  }

  /// A daemon waiting for its readiness line does not answer cancellation, so a stop that only
  /// canceled would wait out the readiness timeout.
  @Test("Stopping cuts a connect in flight short")
  func stopCutsAConnectShort() async throws {
    let clock = TestClock()
    let reported = Reported()
    let first = ScriptedProvider([.connects])
    let blocked = ScriptedProvider([.blocks])
    let builds = Builds([.ready(first), .ready(blocked)])
    let supervisor = supervisor(clock: clock, reported: reported)
    await start(supervisor, builds)
    await first.drop()
    try await clock.waitForSleepers(1)
    clock.advance(by: .seconds(5))
    try await waitUntil("the reconnect to block") { await blocked.isBlocked }

    await supervisor.stop()

    #expect(await blocked.disconnects >= 1)
    #expect(await supervisor.state == .stopped)
  }

  // MARK: - Pending

  @Test("Pending is held: the provider is kept, and publishes on its own")
  func pendingIsHeld() async throws {
    let clock = TestClock()
    let reported = Reported()
    let provider = ScriptedProvider([.pending])
    let builds = Builds([.ready(provider)])
    let supervisor = supervisor(clock: clock, reported: reported)
    await start(supervisor, builds)

    #expect(await supervisor.pendingReason == "signing in")
    #expect(await provider.disconnects == 0, "the daemon mid sign-in was torn down")
    #expect(clock.sleeperCount == 0)

    await provider.publish("https://node.example.test")
    #expect(await supervisor.state == .connected)
    #expect(await supervisor.address == "https://node.example.test")
    await supervisor.stop()
    #expect(await provider.disconnects == 1)
  }

  // MARK: - The session restart

  @Test("A session restart waits for idle, and a stop during the wait reconnects nothing")
  func stopDuringIdleWait() async throws {
    let clock = TestClock()
    let reported = Reported()
    let provider = ScriptedProvider([.connects], requiresRefresh: true)
    let builds = Builds([.ready(provider)])
    // Never idle: a connection a moment ago, every time it is asked.
    let supervisor = supervisor(
      clock: clock, reported: reported,
      refresh: RefreshPolicy(
        interval: .seconds(3600), idleThreshold: .seconds(3600),
        maximumWait: .seconds(600), pollInterval: .seconds(30)),
      lastConnectionAt: { Date() })
    await start(supervisor, builds)

    try await clock.waitForSleepers(1)
    clock.advance(by: .seconds(3600))
    // The restart is now waiting for idle.
    try await waitUntil("the idle wait") { clock.waits.contains(.seconds(30)) }
    try await clock.waitForSleepers(1)

    await supervisor.stop()
    clock.advance(by: .seconds(600))

    #expect(await builds.count == 1, "a stopped supervisor restarted its tunnel")
    #expect(await provider.connects == 1)
  }

  @Test("A session restart that fails is retried on the pace")
  func failedRefreshIsRetried() async throws {
    let clock = TestClock()
    let reported = Reported()
    let first = ScriptedProvider([.connects], requiresRefresh: true)
    let failing = ScriptedProvider([.fails])
    let recovered = ScriptedProvider([.connects])
    let builds = Builds([.ready(first), .ready(failing), .ready(recovered)])
    let supervisor = supervisor(
      clock: clock, reported: reported,
      refresh: RefreshPolicy(
        interval: .seconds(3600), idleThreshold: .seconds(1), maximumWait: .seconds(600),
        pollInterval: .seconds(30)))
    await start(supervisor, builds)

    try await clock.waitForSleepers(1)
    clock.advance(by: .seconds(3600))
    try await waitUntil("the failed restart to wait") {
      await builds.count == 2 && clock.sleeperCount == 1
    }
    #expect(clock.waits.last == .seconds(5))
    clock.advance(by: .seconds(5))

    try await waitUntil("recovered") { await builds.count == 3 }
    try await waitUntil("connected") { await supervisor.state == .connected }
    #expect(await first.disconnects == 1)
    await supervisor.stop()
  }
}
