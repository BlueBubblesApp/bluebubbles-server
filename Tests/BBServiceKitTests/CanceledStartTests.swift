//  CanceledStartTests
//  A start that throws `CancellationError` part-way is stopped and forgotten, and not retried.
//
//  The registry's lanes run each start in a task nothing cancels, so the cancellation that
//  reaches a start is the service's own: work its `start()` awaits, canceled underneath it.
//  The fake here suspends on such work until the test cancels it. Before the fix, the
//  registry returned without stopping the instance and kept it registered, so it read as up
//  (its health was its own), a later start was a no-op, and nothing ever stopped it.

import BBCore
import BBSettings
import BBTestCore
import Foundation
import Testing

@testable import BBServiceKit

/// Carries the recorder and the work each attempt's `start()` waits on.
struct CanceledStartHost: Sendable {
  let recorder = LifecycleRecorder()
  /// The work attempt N waits on, at index N - 1. An attempt past the end waits on nothing.
  let work: [OnceContinuation<Void>]
  /// Attempts that throw an ordinary error before waiting, by attempt number.
  var failing: Set<Int> = []
}

/// A start that waits on work the service owns, the way a pass a `stop()` cancels does.
actor CanceledStartService: Service {
  typealias Host = CanceledStartHost
  struct Failure: Error {}
  static var manifest: ServiceManifest { .minimal(id: "canceled-start") }
  static var restartPolicy: RestartPolicy {
    .backoff(base: .milliseconds(1), max: .milliseconds(1), attempts: 3)
  }
  private let host: CanceledStartHost
  init(host: CanceledStartHost) { self.host = host }

  func start() async throws {
    // Numbered across instances, so a start after the registry dropped one is the next attempt.
    let attempt = await host.recorder.snapshot().filter { $0.hasPrefix("attempt-") }.count + 1
    await host.recorder.record("attempt-\(attempt)")
    if host.failing.contains(attempt) { throw Failure() }
    if attempt <= host.work.count {
      try await host.work[attempt - 1].value()
    }
    await host.recorder.record("started")
  }

  func stop() async { await host.recorder.record("stop") }
  var health: ServiceHealth { get async { .running } }
}

@Suite("A canceled start", .serialized)
struct CanceledStartTests {

  private let id = CanceledStartService.id
  private let stopped = ServiceHealth.inactive(reason: .notStarted)

  @Test("The first attempt canceled part-way is stopped, dropped and not retried")
  func inlineAttempt() async throws {
    let work = OnceContinuation<Void>()
    let host = CanceledStartHost(work: [work])
    let registry = ServiceRegistry(host: host, clock: TestClock(skipsSleeps: true))
    await registry.register(CanceledStartService.self)

    let starting = Task { try await registry.startAll() }
    try await waitUntil("the start to suspend") {
      await host.recorder.snapshot() == ["attempt-1"]
    }
    #expect(await registry.health()[id] == .starting)

    work.resume(throwing: CancellationError())
    try await starting.value
    await registry.settled()

    #expect(await host.recorder.snapshot() == ["attempt-1", "stop"])
    #expect(await registry.service(id) == nil)
    #expect(await registry.health()[id] == stopped)
    #expect(await !registry.isSupervising(id))

    // Not stranded: with the instance dropped, a later start makes a fresh one and runs it.
    await registry.start(id)
    #expect(await host.recorder.snapshot() == ["attempt-1", "stop", "attempt-2", "started"])
    #expect(await registry.health()[id] == .running)
  }

  /// The supervisor's attempts run through the same lane and end the same way: a canceled
  /// retry is undone and ends the supervision rather than scheduling another.
  @Test("A supervised retry canceled part-way is stopped, dropped and ends the supervision")
  func supervisedAttempt() async throws {
    let work = OnceContinuation<Void>()
    // Attempt 1 fails and is retried; attempt 2 waits on `work`, which the test cancels.
    let host = CanceledStartHost(work: [OnceContinuation(), work], failing: [1])
    let registry = ServiceRegistry(host: host, clock: TestClock(skipsSleeps: true))
    await registry.register(CanceledStartService.self)

    try await registry.startAll()
    try await waitUntil("the retry to suspend") {
      await host.recorder.snapshot() == ["attempt-1", "stop", "attempt-2"]
    }
    #expect(await registry.isSupervising(id))

    work.resume(throwing: CancellationError())
    try await waitUntil("the supervision to end") { await !registry.isSupervising(id) }
    await registry.settled()

    #expect(await host.recorder.snapshot() == ["attempt-1", "stop", "attempt-2", "stop"])
    #expect(await registry.service(id) == nil)
    #expect(await registry.health()[id] == stopped)
  }
}
