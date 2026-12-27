//  ServiceRegistryTests
//  The lifecycle the registry owns: dependency-ordered start and stop, settings-change
//  routing, gating, supervision, and the serialization that keeps those from overlapping.
//
//  This replaces hand-maintained ordering. The Electron server started services in one
//  literal order and stopped them in a second, separately maintained one, so a service could
//  be torn down while something still depended on it; here stop order is asserted to be
//  exactly the reverse of start order, and a dependency cycle is rejected at build time
//  rather than deadlocking at launch.
//
//  Two things to know before editing:
//
//  - **Every suite is `.serialized`, and the recorder is per test.** A file-scope recorder
//    reset at the top of each test was shared by suites Swift Testing runs in PARALLEL, so
//    one suite erased another's events mid-run. The tests failed intermittently and in
//    varying combinations, which reads exactly like a product race and was not one. The
//    recorder now arrives through the `Service.init(context:)` the registry already threads,
//    so there is no shared state left to erase.
//  - **The ordering tests gate rather than sleep.** A fake holds its `start()` open until the
//    test releases it, so an assertion about "the stop waited for the start" is about
//    causality and not about the machine being fast enough that day.

import BBSettings
import BBTestCore
import Foundation
import Testing

@testable import BBServiceKit

// MARK: - Test doubles

/// Records lifecycle transitions so ordering can be asserted.
actor LifecycleRecorder {
  private(set) var events: [String] = []
  func record(_ event: String) { events.append(event) }
  func snapshot() -> [String] { events }
  func reset() { events.removeAll() }
}

/// Carries the test's recorder to every service the registry builds.
///
/// The registry already threads a context into each `Service.init(context:)`, so this needs
/// no product change. It exists because a file-scope recorder is shared by suites that Swift
/// Testing runs in PARALLEL: every suite here called `recorder.reset()` at the top of each
/// test, so one suite routinely erased another's events mid-run. That made these tests fail
/// intermittently and in varying combinations, which reads like a product race and is not
/// one. One recorder per test removes the shared state entirely.
struct TestContext: Sendable {
  let recorder: LifecycleRecorder
  /// Held open by a slow fake's `start()` until a test releases it. A gate rather than a
  /// sleep, so the ordering tests below assert on causality and not on a machine being fast.
  var startGate = Gate()
}

/// Suspends callers until opened, then never again.
actor Gate {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { waiters.append($0) }
  }

  func open() {
    isOpen = true
    let pending = waiters
    waiters = []
    for waiter in pending { waiter.resume() }
  }
}

/// Shared lifecycle recording for the fakes below.
///
/// A protocol with default implementations rather than a base class, because `Service`
/// requires `Actor` and actors do not inherit. Each fake is now four lines and none of them
/// needs `@unchecked Sendable`, which is the same trade the product services made.
protocol RecordingService: Service where Host == TestContext {
  // Typed, so the recorder arrives instead of being fished out of an existential with a
  // silent fallback that hid a mis-wired context behind a fresh empty recorder.
  var recorder: LifecycleRecorder { get }
}

extension RecordingService {
  func start() async throws { await recorder.record("start:\(Self.id.rawValue)") }
  func stop() async { await recorder.record("stop:\(Self.id.rawValue)") }
  var health: ServiceHealth { get async { .running } }
}

actor DatabaseService: RecordingService {
  static var manifest: ServiceManifest { .minimal(id: "database") }
  let recorder: LifecycleRecorder
  init(host: TestContext) { recorder = host.recorder }
}

actor HTTPService: RecordingService {
  static var manifest: ServiceManifest {
    .minimal(id: "http", dependencies: [ServiceIdentifier("database")])
  }
  let recorder: LifecycleRecorder
  init(host: TestContext) { recorder = host.recorder }
}

/// Depends on http, so a restart of http must cascade to it.
actor ProxyService: RecordingService {
  static var manifest: ServiceManifest {
    .minimal(id: "proxy", dependencies: [ServiceIdentifier("http")])
  }
  let recorder: LifecycleRecorder
  init(host: TestContext) { recorder = host.recorder }
}

// MARK: - Ordering

@Suite("Start and stop ordering", .serialized)
struct OrderingTests {

  @Test("Dependencies start before dependents")
  func startOrderIsDerived() async throws {
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(host: TestContext(recorder: recorder))
    // Registered out of order deliberately: the order must come from the graph, not
    // from registration sequence.
    await registry.register(ProxyService.self)
    await registry.register(HTTPService.self)
    await registry.register(DatabaseService.self)

    try await registry.startAll()
    await registry.settled()

    let events = await recorder.snapshot()
    let dbIndex = try #require(events.firstIndex(of: "start:database"))
    let httpIndex = try #require(events.firstIndex(of: "start:http"))
    let proxyIndex = try #require(events.firstIndex(of: "start:proxy"))
    #expect(dbIndex < httpIndex)
    #expect(httpIndex < proxyIndex)
  }

  /// A stop order kept by hand drifts from the start order, which is how a service can be
  /// torn down while something still depends on it.
  @Test("Stop order is exactly the reverse of start order")
  func stopOrderIsReversed() async throws {
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(host: TestContext(recorder: recorder))
    await registry.register(DatabaseService.self)
    await registry.register(HTTPService.self)
    await registry.register(ProxyService.self)

    try await registry.startAll()
    await registry.settled()
    await registry.stopAll()

    let events = await recorder.snapshot()
    let stops = events.filter { $0.hasPrefix("stop:") }
    #expect(stops == ["stop:proxy", "stop:http", "stop:database"])
  }

  /// A cycle is a programming error and must fail loudly at launch rather than deadlock.
  @Test("A dependency cycle is rejected")
  func cycleIsDetected() async throws {
    actor A: RecordingService {
      static var manifest: ServiceManifest {
        .minimal(id: "a", dependencies: [ServiceIdentifier("b")])
      }
      let recorder: LifecycleRecorder
      init(host: TestContext) { recorder = host.recorder }
    }
    actor B: RecordingService {
      static var manifest: ServiceManifest {
        .minimal(id: "b", dependencies: [ServiceIdentifier("a")])
      }
      let recorder: LifecycleRecorder
      init(host: TestContext) { recorder = host.recorder }
    }

    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(host: TestContext(recorder: recorder))
    await registry.register(A.self)
    await registry.register(B.self)

    await #expect(throws: (any Error).self) {
      try await registry.startAll()
    }
  }

  @Test("An unknown dependency is rejected")
  func unknownDependencyIsRejected() async throws {
    actor Orphan: RecordingService {
      static var manifest: ServiceManifest {
        .minimal(id: "orphan", dependencies: [ServiceIdentifier("does-not-exist")])
      }
      let recorder: LifecycleRecorder
      init(host: TestContext) { recorder = host.recorder }
    }
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(host: TestContext(recorder: recorder))
    await registry.register(Orphan.self)
    await #expect(throws: (any Error).self) {
      try await registry.startAll()
    }
  }
}

// MARK: - Settings changes

/// Watches socket_port and asks for a restart, like the real HTTP service.
actor ConfigurableHTTPService: RecordingService, ConfigurableService {
  static var manifest: ServiceManifest {
    .minimal(id: "http", dependencies: [ServiceIdentifier("database")])
  }
  let recorder: LifecycleRecorder
  init(host: TestContext) { recorder = host.recorder }
  static var watchedSettings: Set<String> { ["socket_port", "use_custom_certificate"] }

  func apply(_ change: SettingsChange) async throws -> ReloadAction {
    await recorder.record("apply:http")
    return .restart
  }
}

/// Watches nothing relevant, so it must not be consulted.
actor UninterestedService: RecordingService, ConfigurableService {
  static var manifest: ServiceManifest { .minimal(id: "uninterested") }
  let recorder: LifecycleRecorder
  init(host: TestContext) { recorder = host.recorder }
  static var watchedSettings: Set<String> { ["auto_caffeinate"] }

  func apply(_ change: SettingsChange) async throws -> ReloadAction {
    await recorder.record("apply:uninterested")
    return .none
  }
}

@Suite("Settings change routing", .serialized)
struct ChangeRoutingTests {

  /// Only services watching an affected key are consulted. This is what replaces the
  /// 160-line if-chain in handleConfigUpdate.
  @Test("Only intersecting services are consulted")
  func routesByIntersection() async throws {
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(host: TestContext(recorder: recorder))
    await registry.register(DatabaseService.self)
    await registry.register(ConfigurableHTTPService.self)
    await registry.register(UninterestedService.self)

    try await registry.startAll()
    await registry.settled()
    await recorder.reset()

    await registry.apply(SettingsChange(changedKeys: ["socket_port"]))
    await registry.settled()

    let events = await recorder.snapshot()
    #expect(events.contains("apply:http"))
    #expect(!events.contains("apply:uninterested"))
  }

  /// Restarting a service restarts what depends on it, automatically, rather than through a
  /// flag each caller has to remember to set.
  @Test("A restart cascades to dependents")
  func restartCascades() async throws {
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(host: TestContext(recorder: recorder))
    await registry.register(DatabaseService.self)
    await registry.register(ConfigurableHTTPService.self)
    await registry.register(ProxyService.self)

    try await registry.startAll()
    await registry.settled()
    await recorder.reset()

    await registry.apply(SettingsChange(changedKeys: ["socket_port"]))
    await registry.settled()

    let events = await recorder.snapshot()
    // proxy depends on http, so it goes down and comes back too.
    #expect(events.contains("stop:proxy"))
    #expect(events.contains("stop:http"))
    #expect(events.contains("start:http"))
    #expect(events.contains("start:proxy"))
    // Database was untouched.
    #expect(!events.contains("stop:database"))
  }

  @Test("An unrelated change restarts nothing")
  func unrelatedChangeIsInert() async throws {
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(host: TestContext(recorder: recorder))
    await registry.register(DatabaseService.self)
    await registry.register(ConfigurableHTTPService.self)

    try await registry.startAll()
    await registry.settled()
    await recorder.reset()

    await registry.apply(SettingsChange(changedKeys: ["tutorial_is_done"]))
    await registry.settled()

    #expect(await recorder.snapshot().isEmpty)
  }
}

/// Watches the same key `ConfigurableHTTPService` does, and writes nothing.
actor PortWatchingService: RecordingService, ConfigurableService {
  static var manifest: ServiceManifest { .minimal(id: "port-watcher") }
  let recorder: LifecycleRecorder
  init(host: TestContext) { recorder = host.recorder }
  static var watchedSettings: Set<String> { ["socket_port"] }

  func apply(_ change: SettingsChange) async throws -> ReloadAction {
    await recorder.record("apply:port-watcher")
    return .none
  }
}

/// A service's own write is state, not an edit: the registry hands it to everybody who
/// watches the key EXCEPT its writer. Without that, a connection method storing the token of
/// the share it had just reserved restarted the tunnel it reserved it for.
@Suite("Settings change routing: a service's own writes", .serialized)
struct OwnWriteRoutingTests {

  private func started() async throws -> (ServiceRegistry<TestContext>, LifecycleRecorder) {
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(host: TestContext(recorder: recorder))
    await registry.register(DatabaseService.self)
    await registry.register(ConfigurableHTTPService.self)
    await registry.register(PortWatchingService.self)
    try await registry.startAll()
    await recorder.reset()
    return (registry, recorder)
  }

  @Test("A service is not handed a key it wrote itself")
  func writerIsSkipped() async throws {
    let (registry, recorder) = try await started()

    await registry.apply(
      SettingsChange(changedKeys: ["socket_port"], writtenBy: SettingsWriter("http")))

    let events = await recorder.snapshot()
    #expect(!events.contains("apply:http"))
    #expect(!events.contains("stop:http"))
  }

  @Test("Every other service watching that key still hears about it")
  func otherWatchersHearIt() async throws {
    let (registry, recorder) = try await started()

    await registry.apply(
      SettingsChange(changedKeys: ["socket_port"], writtenBy: SettingsWriter("http")))

    #expect(await recorder.snapshot().contains("apply:port-watcher"))
  }

  @Test("The same key written by somebody else reaches the service that also writes it")
  func anEditStillRestarts() async throws {
    let (registry, recorder) = try await started()

    await registry.apply(SettingsChange(changedKeys: ["socket_port"]))

    let events = await recorder.snapshot()
    #expect(events.contains("apply:http"))
    #expect(events.contains("stop:http"))
  }

  @Test("Another key traveling with the service's own write still reaches it")
  func aMixedBatchStillRestarts() async throws {
    let (registry, recorder) = try await started()

    await registry.apply(
      SettingsChange(
        changedKeys: ["socket_port", "use_custom_certificate"],
        writers: ["socket_port": SettingsWriter("http")]))

    #expect(await recorder.snapshot().contains("apply:http"))
  }
}

// MARK: - Gating and permissions

actor DecliningService: RecordingService, GatedService {
  static var manifest: ServiceManifest { .minimal(id: "declining") }
  let recorder: LifecycleRecorder
  init(host: TestContext) { recorder = host.recorder }
  func canRun() async -> Bool { false }
}

actor PermissionGatedService: RecordingService {
  static var manifest: ServiceManifest {
    .minimal(
      id: "needs-fda",
      permissions: [.init(.fullDiskAccess, .required, purpose: "to read the database")]
    )
  }
  let recorder: LifecycleRecorder
  init(host: TestContext) { recorder = host.recorder }
}

@Suite("Gating", .serialized)
struct GatingTests {

  /// Declining is a normal state, not a failure; it is how only the configured proxy
  /// starts, replacing Proxy.canStart().
  @Test("A gated service that declines does not start")
  func gateDeclines() async throws {
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(host: TestContext(recorder: recorder))
    await registry.register(DecliningService.self)
    try await registry.startAll()
    await registry.settled()
    #expect(!(await recorder.snapshot()).contains("start:declining"))
  }

  /// A missing permission produces a precise inactive state rather than an obscure
  /// failure at first use.
  @Test("A missing permission blocks the start")
  func permissionBlocksStart() async throws {
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(
      host: TestContext(recorder: recorder),
      permissionCheck: { permission in permission != .fullDiskAccess }
    )
    await registry.register(PermissionGatedService.self)
    try await registry.startAll()
    await registry.settled()
    #expect(!(await recorder.snapshot()).contains("start:needs-fda"))
  }

  @Test("A granted permission allows the start")
  func permissionAllowsStart() async throws {
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(
      host: TestContext(recorder: recorder), permissionCheck: { _ in true })
    await registry.register(PermissionGatedService.self)
    try await registry.startAll()
    await registry.settled()
    #expect((await recorder.snapshot()).contains("start:needs-fda"))
  }
}

// MARK: - Supervision

actor FailingService: Service {
  static var manifest: ServiceManifest { .minimal(id: "failing") }
  static var restartPolicy: RestartPolicy {
    .backoff(base: .milliseconds(1), max: .milliseconds(5), attempts: 3)
  }
  let recorder: LifecycleRecorder
  // Typed, so the recorder arrives instead of being fished out of an existential with a
  // silent fallback that hid a mis-wired context behind a fresh empty recorder.
  init(host: TestContext) {
    recorder = host.recorder
  }
  func start() async throws {
    await recorder.record("attempt:failing")
    throw TestFailure.always
  }
  func stop() async { await recorder.record("stop:failing") }
  var health: ServiceHealth { get async { .failed(reason: "always") } }
}

@Suite("Supervision", .serialized)
struct SupervisionTests {

  /// Exhausting the policy raises an alert. It does NOT relaunch the application, which is
  /// what the reference does: its proxy supervisor gives up after `maxTries = 10` and calls
  /// `Server().relaunch()`, restarting everything because one tunnel failed.
  @Test("Exhausting the policy alerts rather than relaunching")
  func exhaustionAlerts() async throws {
    let recorder = LifecycleRecorder()
    actor AlertBox {
      var count = 0
      func bump() { count += 1 }
      func get() -> Int { count }
    }
    let alerts = AlertBox()

    let registry = ServiceRegistry(
      host: TestContext(recorder: recorder),
      onAlert: { _, _ in await alerts.bump() }
    )
    await registry.register(FailingService.self)
    try await registry.startAll()

    // Polled rather than slept on. `start` awaits only the FIRST attempt; the retries run
    // in the background under their backoff, so any fixed wait is a race that passes on a
    // quiet machine and fails on a busy one.
    let attempts = try await waitFor("three attempts and the alert") {
      let attempts = (await recorder.snapshot()).filter { $0 == "attempt:failing" }.count
      let raised = await alerts.get()
      return attempts >= 3 && raised >= 1 ? attempts : nil
    }

    #expect(attempts == 3)
    // Exactly one alert: the policy is exhausted once, not once per failed attempt.
    #expect(await alerts.get() == 1)
  }

  /// A start that fails part-way has done part of its work, and a retry on top of it leaked
  /// that part every time: the Private API service found five bound sockets this way. So
  /// every failed attempt is stopped before the next one runs, and the last before the
  /// registry gives up, which `Service.start()` states as the contract.
  @Test("Every failed start is stopped before the next attempt and before giving up")
  func failedStartsAreStopped() async throws {
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(host: TestContext(recorder: recorder))
    await registry.register(FailingService.self)
    try await registry.startAll()

    let events = try await waitFor("three stops") {
      let events = await recorder.snapshot()
      return events.filter { $0 == "stop:failing" }.count >= 3 ? events : nil
    }

    #expect(
      events == [
        "attempt:failing", "stop:failing",
        "attempt:failing", "stop:failing",
        "attempt:failing", "stop:failing",
      ])
  }

  /// Giving up drops the dead instance. Left in place, it answered `health` with whatever a
  /// stopped service says, made `start` a no-op, and was handed every settings change, so
  /// nothing short of restarting the server brought the service back.
  @Test("A service given up on reports failed, and a later start tries again")
  func gaveUpIsFailedAndStartable() async throws {
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(host: TestContext(recorder: recorder))
    await registry.register(FailingService.self)
    try await registry.startAll()

    let health = try await waitFor("the registry to give up") { () -> ServiceHealth? in
      guard (await recorder.snapshot()).filter({ $0 == "stop:failing" }).count >= 3 else {
        return nil
      }
      let health = await registry.health()[FailingService.id]
      if case .failed = health { return health }
      return nil
    }
    // The service's own account, not the error's sentence: `FailingService` reports one, and
    // the registry keeps it because it was written for the row it appears in.
    #expect(health == .failed(reason: "always"))
    #expect(await registry.service(FailingService.id) == nil)

    await registry.start(FailingService.id)
    #expect((await recorder.snapshot()).filter { $0 == "attempt:failing" }.count == 4)
  }
}

enum TestFailure: Error { case always }

// MARK: - Lifecycle serialization

/// A start that does not return until the test lets it, recording where each transition
/// begins and ends so an overlap is visible in the event list.
actor SlowService: RecordingService {
  static var manifest: ServiceManifest { .minimal(id: "slow") }
  let recorder: LifecycleRecorder
  let gate: Gate
  init(host: TestContext) {
    recorder = host.recorder
    gate = host.startGate
  }
  func start() async throws {
    await recorder.record("start-begin")
    await gate.wait()
    await recorder.record("start-end")
  }
  func stop() async {
    await recorder.record("stop-begin")
    await recorder.record("stop-end")
  }
}

/// Fails once, then starts slowly on the retry, so a stop can arrive while the SUPERVISOR
/// has a start in flight, which is the path the first attempt's ordering never covered.
actor FlakyService: Service {
  struct Failure: Error {}
  typealias Host = TestContext
  static var manifest: ServiceManifest { .minimal(id: "flaky") }
  static var restartPolicy: RestartPolicy {
    .backoff(base: .milliseconds(10), max: .milliseconds(10), attempts: 5)
  }
  let recorder: LifecycleRecorder
  let gate: Gate
  private var attempts = 0
  init(host: TestContext) {
    recorder = host.recorder
    gate = host.startGate
  }
  func start() async throws {
    attempts += 1
    await recorder.record("attempt-\(attempts)")
    if attempts == 1 { throw Failure() }
    await gate.wait()
    await recorder.record("start-end")
  }
  func stop() async { await recorder.record("stop") }
  var health: ServiceHealth { get async { .running } }
}

@Suite("Lifecycle serialization", .serialized)
struct LifecycleSerializationTests {

  /// Polls the recorder until `event` appears, bounded so a regression fails rather than hangs.
  private func waitFor(_ event: String, in recorder: LifecycleRecorder) async throws {
    try await waitUntil(event) { await recorder.snapshot().contains(event) }
  }

  /// No `-begin` may be followed by another `-begin` before its own `-end`.
  private func neverOverlaps(_ events: [String]) -> Bool {
    var open: String?
    for event in events where event.hasSuffix("-begin") || event.hasSuffix("-end") {
      let name = String(event.prefix { $0 != "-" })
      if event.hasSuffix("-begin") {
        guard open == nil else { return false }
        open = name
      } else {
        guard open == name else { return false }
        open = nil
      }
    }
    return open == nil
  }

  @Test("A stop that arrives during a start waits for the start")
  func stopWaitsForStart() async throws {
    let recorder = LifecycleRecorder()
    let context = TestContext(recorder: recorder)
    let registry = ServiceRegistry(host: context)
    await registry.register(SlowService.self)
    let id = SlowService.id

    let starter = Task { await registry.start(id) }
    try await waitFor("start-begin", in: recorder)
    #expect(await registry.health()[id] == .starting)

    let startLane = try #require(await registry.laneTicket(id))
    let stopper = Task { await registry.stop(id) }
    try await waitForQueue(behind: startLane, of: id, in: registry)
    #expect(!(await recorder.snapshot().contains("stop-begin")), "stop ran underneath the start")

    await context.startGate.open()
    await starter.value
    await stopper.value

    #expect(await recorder.snapshot() == ["start-begin", "start-end", "stop-begin", "stop-end"])
    #expect(await registry.service(id) == nil)
    #expect(await registry.health()[id] == .inactive(reason: .notStarted))
  }

  @Test("Two restarts of one service never interleave")
  func restartsAreSerialized() async throws {
    let recorder = LifecycleRecorder()
    let context = TestContext(recorder: recorder)
    let registry = ServiceRegistry(host: context)
    await registry.register(SlowService.self)
    let id = SlowService.id
    await context.startGate.open()
    try await registry.startAll()

    async let first: Void = registry.restart(id)
    async let second: Void = registry.restart(id)
    _ = await (first, second)

    let events = await recorder.snapshot()
    #expect(neverOverlaps(events), "lifecycle transitions overlapped: \(events)")
    #expect(events.filter { $0 == "start-begin" }.count == 3)
    #expect(events.filter { $0 == "stop-begin" }.count == 2)
    // Each restart is a stop THEN a start, and the second restart's stop follows the
    // first restart's start.
    #expect(
      events == [
        "start-begin", "start-end",
        "stop-begin", "stop-end", "start-begin", "start-end",
        "stop-begin", "stop-end", "start-begin", "start-end",
      ])
    #expect(await registry.service(id) != nil)
  }

  @Test("A stop during a supervised retry waits for the attempt and schedules no more")
  func stopWaitsForSupervisedRetry() async throws {
    let recorder = LifecycleRecorder()
    let context = TestContext(recorder: recorder)
    let clock = TestClock()
    let registry = ServiceRegistry(host: context, clock: clock)
    await registry.register(FlakyService.self)
    let id = FlakyService.id

    // Attempt 1 fails inline; the supervisor waits out its backoff on the test clock, and
    // attempt 2 begins when the clock passes it.
    await registry.start(id)
    try await clock.waitForSleepers(1)
    clock.advance(by: .milliseconds(10))
    try await waitFor("attempt-2", in: recorder)
    #expect(await registry.health()[id] == .starting)

    let attemptLane = try #require(await registry.laneTicket(id))
    let stopper = Task { await registry.stop(id) }
    try await waitForQueue(behind: attemptLane, of: id, in: registry)
    // The one stop so far is the failed first attempt being undone.
    #expect(
      await recorder.snapshot().filter { $0 == "stop" }.count == 1,
      "stop ran underneath the retry")

    await context.startGate.open()
    await stopper.value
    await registry.settled()

    // Nothing is waiting to try again: a supervisor the stop had not canceled would be
    // parked on the clock for its next backoff, or holding the lane for another attempt.
    #expect(clock.sleeperCount == 0, "a further attempt is still scheduled")
    #expect(
      await recorder.snapshot() == ["attempt-1", "stop", "attempt-2", "start-end", "stop"])
    #expect(await registry.service(id) == nil)
  }

  /// Returns once an operation has been queued in `id`'s lane behind `lane`: the moment a
  /// stop that interleaved would already have run. A lane holds the LAST operation issued, so
  /// a new entry is the queued one.
  private func waitForQueue(
    behind lane: UInt64, of id: ServiceIdentifier,
    in registry: ServiceRegistry<TestContext>
  ) async throws {
    try await waitUntil("an operation queued behind the one in flight") {
      await registry.laneTicket(id) != lane
    }
  }
}

// MARK: - Start priority

/// Slow to start by nature, and named so that identifier order would put it ahead of `proxy`.
actor InjectorService: RecordingService {
  static var manifest: ServiceManifest {
    .minimal(id: "injector", dependencies: [ServiceIdentifier("database")])
  }
  static var startPriority: StartPriority { .late }
  let recorder: LifecycleRecorder
  init(host: TestContext) { recorder = host.recorder }
}

/// Declares nothing about priority and depends on the late one; named so that identifier
/// order would visit it, and through it the injector, ahead of `proxy`.
actor FollowerService: RecordingService {
  static var manifest: ServiceManifest {
    .minimal(id: "follower", dependencies: [ServiceIdentifier("injector")])
  }
  let recorder: LifecycleRecorder
  init(host: TestContext) { recorder = host.recorder }
}

/// Starts straight after its dependency, and named so that identifier order would put it last.
actor ZEarlyService: RecordingService {
  static var manifest: ServiceManifest {
    .minimal(id: "zearly", dependencies: [ServiceIdentifier("http")])
  }
  static var startPriority: StartPriority { .early }
  let recorder: LifecycleRecorder
  init(host: TestContext) { recorder = host.recorder }
}

/// Independent of everything, and named so that identifier order puts it ahead of `database`.
actor AlphaService: RecordingService {
  static var manifest: ServiceManifest { .minimal(id: "alpha") }
  let recorder: LifecycleRecorder
  init(host: TestContext) { recorder = host.recorder }
}

@Suite("Start priority", .serialized)
struct StartPriorityTests {

  /// The socket's case: its sessions are accepted by the HTTP listener, so every service
  /// between the two is a window in which a client connects and gets no heartbeat.
  @Test("An early service starts straight after its last dependency, and nothing else moves")
  func earlyFollowsItsDependency() async throws {
    let registry = ServiceRegistry(host: TestContext(recorder: LifecycleRecorder()))
    await registry.register(ZEarlyService.self)
    await registry.register(ProxyService.self)
    await registry.register(HTTPService.self)
    await registry.register(DatabaseService.self)
    await registry.register(AlphaService.self)

    let order = try await registry.resolveStartOrder().map(\.rawValue)
    // `alpha` stays ahead of `database`: the early service's dependencies are not pulled
    // forward, which would start the HTTP API ahead of services it never declared it needs.
    #expect(order == ["alpha", "database", "http", "zearly", "proxy"])
  }

  /// Services start one at a time, so a late service and everything that depends on it come
  /// after every service the graph leaves free of it, whatever their identifiers sort as.
  @Test("A late service starts after the services that do not need it")
  func lateStartsAfterIndependentServices() async throws {
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(host: TestContext(recorder: recorder))
    await registry.register(FollowerService.self)
    await registry.register(InjectorService.self)
    await registry.register(ProxyService.self)
    await registry.register(HTTPService.self)
    await registry.register(DatabaseService.self)

    let order = try await registry.resolveStartOrder().map(\.rawValue)
    #expect(order == ["database", "http", "proxy", "injector", "follower"])
  }

  @Test("Stop order is still the exact reverse")
  func stopOrderIsReversedWithPriorities() async throws {
    let recorder = LifecycleRecorder()
    let registry = ServiceRegistry(host: TestContext(recorder: recorder))
    await registry.register(FollowerService.self)
    await registry.register(InjectorService.self)
    await registry.register(ProxyService.self)
    await registry.register(HTTPService.self)
    await registry.register(DatabaseService.self)

    try await registry.startAll()
    await registry.settled()
    await registry.stopAll()

    let events = await recorder.snapshot()
    let starts = events.filter { $0.hasPrefix("start:") }.map { $0.dropFirst("start:".count) }
    let stops = events.filter { $0.hasPrefix("stop:") }.map { $0.dropFirst("stop:".count) }
    #expect(Array(stops.reversed()) == starts)
  }
}
