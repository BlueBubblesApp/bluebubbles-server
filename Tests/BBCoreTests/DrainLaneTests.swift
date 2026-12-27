//  DrainLaneTests
//  Work marked as owed is done by one drainer, on its owner, until nothing is owed.
//
//  Each test drives the real lane over an actor that counts its passes. Waits run on a
//  `TestClock`, so a debounce or a backoff is moved by hand rather than slept out.

import BBTestCore
import Foundation
import Testing

@testable import BBCore

@Suite("Drain lane")
struct DrainLaneTests {

  /// An owner whose pass records what was owed when it ran, and can be held part-way.
  actor Store {
    let lane: DrainLane
    /// The state a pass writes. Changed by `change`, read by the pass as it runs.
    private(set) var value = 0
    private(set) var written: [Int] = []
    private(set) var running = 0
    private(set) var overlapped = false
    /// Passes that refuse, in order: true refuses that pass.
    var refusals: [Bool] = []
    var hold: OnceContinuation<Void>?
    let backoff: Duration

    init(clock: any Clock<Duration> = ContinuousClock(), backoff: Duration = .seconds(60)) {
      self.lane = DrainLane(clock: clock)
      self.backoff = backoff
    }

    func change(to value: Int, after delay: Duration = .zero) {
      self.value = value
      lane.markDirty(on: self, after: delay) { await $0.pass() }
    }

    func holdNextPass() -> OnceContinuation<Void> {
      let gate = OnceContinuation<Void>()
      hold = gate
      return gate
    }

    func refuse(_ passes: [Bool]) { refusals = passes }

    private func pass() async {
      running += 1
      if running > 1 { overlapped = true }
      defer { running -= 1 }
      if let gate = hold {
        hold = nil
        try? await gate.value()
      }
      if !refusals.isEmpty, refusals.removeFirst() {
        lane.retry(on: self, after: backoff) { await $0.pass() }
        return
      }
      written.append(value)
    }
  }

  @Test("A mark during a pass is picked up by another pass, never one beside it")
  func marksDuringAPassRideTheSameDrainer() async throws {
    let store = Store()
    let gate = await store.holdNextPass()
    await store.change(to: 1)
    try await waitUntil("the first pass to start") { await store.running == 1 }
    await store.change(to: 2)
    await store.change(to: 3)
    gate.resume(returning: ())
    await store.lane.flush()
    // The held pass read its value after it was released; the marks during it cost one more.
    #expect(await store.written == [3, 3])
    #expect(await !store.overlapped)
    #expect(!store.lane.isDraining)
  }

  @Test("A burst inside the debounce is one pass, with the newest state")
  func debounceCoalesces() async throws {
    let clock = TestClock()
    let store = Store(clock: clock)
    await store.change(to: 1, after: .seconds(5))
    try await clock.waitForSleepers(1)
    await store.change(to: 2, after: .seconds(5))
    await store.change(to: 3, after: .seconds(5))
    clock.advance(by: .seconds(5))
    try await waitUntil("the pass") { await store.written == [3] }
    #expect(clock.waits == [.seconds(5)])
  }

  @Test("A flush cuts the debounce short and waits for the pass")
  func flushSpendsTheDebounce() async throws {
    let clock = TestClock()
    let store = Store(clock: clock)
    await store.change(to: 7, after: .seconds(5))
    try await clock.waitForSleepers(1)
    await store.lane.flush()
    #expect(await store.written == [7])
    #expect(!store.lane.isDraining)
  }

  @Test("A refused pass backs off, and a flush ends rather than retrying it at once")
  func backoffEndsAFlush() async throws {
    let clock = TestClock()
    let store = Store(clock: clock, backoff: .seconds(30))
    await store.refuse([true, false])
    await store.change(to: 1)
    try await clock.waitForSleepers(1)
    // Waiting out the backoff: a flush hastens it once, and the attempt it makes succeeds.
    await store.lane.flush()
    #expect(await store.written == [1])
    // Refused again, while a flush is waiting: the flush returns at the backoff, and the
    // retry stands rather than being hastened into a second refusal.
    await store.refuse([true, false])
    let gate = await store.holdNextPass()
    await store.change(to: 2)
    try await waitUntil("the pass to start") { await store.running == 1 }
    let flushing = Task { await store.lane.flush() }
    try await waitUntil("the flush to wait") { store.lane.waitingFlushes == 1 }
    gate.resume(returning: ())
    await flushing.value
    #expect(await store.written == [1])
    #expect(store.lane.isDraining)
    try await clock.waitForSleepers(1)
    clock.advance(by: .seconds(30))
    try await waitUntil("the retry") { await store.written == [1, 2] }
  }

  @Test("A mark the owner makes as the drainer finishes starts a new one")
  func markAfterTheLastPassStartsADrainer() async throws {
    let store = Store()
    for value in 1...100 {
      await store.change(to: value)
      if value.isMultiple(of: 10) { await store.lane.flush() }
    }
    await store.lane.flush()
    #expect(await store.written.last == 100)
    #expect(await !store.overlapped)
  }

  /// The pass in flight finishes with the state it reads; what was marked after it is dropped.
  @Test("stop() drops what is owed and waits for the pass in flight")
  func stopDropsWhatIsOwed() async throws {
    let clock = TestClock()
    let store = Store(clock: clock)
    let gate = await store.holdNextPass()
    await store.change(to: 1)
    try await waitUntil("the pass to start") { await store.running == 1 }
    await store.change(to: 2, after: .seconds(5))
    let stopping = Task { await store.lane.stop() }
    gate.resume(returning: ())
    await stopping.value
    #expect(await store.running == 0)
    #expect(await store.written == [2])
    #expect(!store.lane.isDraining)
  }

  @Test("A waiting flush returns when the lane stops or its owner is released")
  func flushReleasesOnStopAndRelease() async throws {
    let clock = TestClock()
    var store: Store? = Store(clock: clock)
    let lane = store!.lane
    let gate = await store!.holdNextPass()
    await store!.change(to: 1)
    try await waitUntil("the pass to start") { await store!.running == 1 }
    let flushing = Task { await lane.flush() }
    try await waitUntil("the flush to wait") { lane.waitingFlushes == 1 }
    gate.resume(returning: ())
    store = nil
    await lane.stop()
    await flushing.value
    #expect(!lane.isDraining)
  }
}
