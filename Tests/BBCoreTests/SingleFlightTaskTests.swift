//  SingleFlightTaskTests
//  An on-demand task clears its handle on its owner as its body returns.
//
//  The property under test is the gap `OwnedTask` leaves: work the owner runs straight after a
//  body has finished must find nothing running, or it starts nothing and the feature stays
//  down. Each test drives the real type; none sleeps for a fixed time.

import BBCore
import BBTestCore
import Foundation
import Testing

@Suite("Single-flight task")
struct SingleFlightTaskTests {

  /// An owner whose body records that it is done as its last act. `consistent` is read on the
  /// owner, so it can never observe the body's end without the handle having cleared.
  actor Owner {
    let flight = SingleFlightTask()
    private(set) var bodies = 0
    private(set) var finished = 0
    private(set) var startedFromThen = false
    /// True from a body's last statement until the next start: what the owner can see of
    /// "the body has finished".
    private var lastFinished = true
    private var release: OnceContinuation<Void>?

    func start(holding: Bool = false, restartFromThen: Bool = false) -> Bool {
      let gate = holding ? OnceContinuation<Void>() : nil
      if let gate { release = gate }
      let started = flight.runIfIdle(on: self) { owner in
        owner.bodies += 1
        try? await gate?.value()
        owner.finished += 1
        owner.lastFinished = true
      } then: { owner in
        guard restartFromThen else { return }
        owner.startedFromThen = owner.flight.runIfIdle(on: owner) { _ in }
      }
      // In the same turn as the start, so nothing on the owner sees the new run as finished.
      if started { lastFinished = false }
      return started
    }

    func letItFinish() { release?.resume(returning: ()) }

    /// False if a finished body could be seen with its handle still set.
    var consistent: Bool { !(lastFinished && flight.isRunning) }
  }

  @Test("Work the owner runs as the body returns finds the slot free")
  func clearsOnTheOwner() async throws {
    let owner = Owner()
    #expect(await owner.start(restartFromThen: true))
    try await waitUntil("the first body and its follow-up to run") {
      await owner.startedFromThen
    }
  }

  @Test("The owner never sees a finished body still holding the slot")
  func noGapOnTheOwner() async throws {
    let owner = Owner()
    let watcher = Task {
      var inconsistent = 0
      while !Task.isCancelled {
        if await !owner.consistent { inconsistent += 1 }
        await Task.yield()
      }
      return inconsistent
    }
    for _ in 0..<200 {
      _ = await owner.start()
      await owner.flight.wait()
    }
    watcher.cancel()
    #expect(await watcher.value == 0)
  }

  @Test("A second start while one runs is refused")
  func singleFlight() async throws {
    let owner = Owner()
    #expect(await owner.start(holding: true))
    #expect(await !owner.start())
    await owner.letItFinish()
    await owner.flight.wait()
    #expect(await owner.bodies == 1)
  }

  @Test("A canceled body that a new one replaced neither clears it nor runs its then")
  func replacedBodyLeavesSuccessorAlone() async throws {
    actor Recorder {
      let flight = SingleFlightTask()
      var thens: [String] = []
      var ended: [String] = []
      var gates: [String: OnceContinuation<Void>] = [:]

      func start(_ name: String) {
        let gate = OnceContinuation<Void>()
        gates[name] = gate
        flight.runIfIdle(on: self) { recorder in
          // Waits for its gate even when canceled, so it ends after its successor began.
          _ = try? await gate.value()
          recorder.ended.append(name)
        } then: { recorder in
          recorder.thens.append(name)
        }
      }

      func open(_ name: String) { gates[name]?.resume(returning: ()) }
      func cancel() { flight.cancel() }
    }
    let recorder = Recorder()
    await recorder.start("first")
    await recorder.cancel()
    await recorder.start("second")
    await recorder.open("first")
    try await waitUntil("the first body to end") { await recorder.ended == ["first"] }
    // The first body has ended; the second still holds the slot.
    #expect(recorder.flight.isRunning)
    await recorder.open("second")
    try await waitUntil("the second body's then") { await recorder.thens == ["second"] }
    #expect(!recorder.flight.isRunning)
  }

  @Test("stop() cancels the body and waits for it")
  func stopWaits() async {
    let finished = Locked(false)
    actor Holder {
      let flight = SingleFlightTask()
      func start(_ finished: Locked<Bool>) {
        flight.runIfIdle(on: self) { _ in
          try? await Task.sleep(for: .seconds(60))
          finished.withLock { $0 = true }
        }
      }
    }
    let holder = Holder()
    await holder.start(finished)
    await holder.flight.stop()
    #expect(finished.value)
    #expect(!holder.flight.isRunning)
  }

  @MainActor
  @Test("The main-actor overload clears on the main actor")
  func mainActorClears() async throws {
    let flight = SingleFlightTask()
    let sawFree = Locked<Bool?>(nil)
    flight.runIfIdle {
      // Scheduled from the body, so it runs on the main actor after the body has returned.
      Task { @MainActor in sawFree.withLock { $0 = !flight.isRunning } }
    }
    let free = try await waitFor("the follow-up to run") { sawFree.value }
    #expect(free)
  }
}
