//  DrainLane
//  Work that is marked as owed, and done by one drainer, on demand, on its owner.
//
//  The shape: an owner (an actor) holds some state that has to be written somewhere — a
//  table, a store, a socket — and changes it far more often than a write is worth. So a
//  change MARKS the work as owed and returns, and one drainer, started on the first mark,
//  runs passes on the owner until nothing is owed. A pass reads the owner's state as it is
//  when the pass runs, never a snapshot taken at the mark, so the last pass always carries
//  the newest state and a burst of changes costs one or two passes rather than one each.
//
//  Written by hand, the shape is a bare `Task?`, a flag, a generation counter and a wait for
//  "settled" in each owner, and each is a place to get it wrong: a handle cleared off the
//  owner loses a mark that arrives in the gap, and a "settled" that spins on `Task.yield()`
//  burns a core and bounds nothing. The rules:
//
//  - **One drainer, cleared on the owner.** A mark while a pass runs is picked up by the next
//    pass of the same drainer. The drainer decides it is done and clears its handle in one
//    synchronous step on the owner, so a mark arriving a moment later starts a new one.
//  - **A wait before a pass is a debounce or a backoff.** `markDirty(after:)` holds the next
//    pass back so a burst rides along; marks during the wait join it rather than hastening
//    it. `retry(after:)` is the backoff a pass asks for when its write was refused, and it
//    wins over a debounce for the next pass.
//  - **`flush()` is one attempt now, and then settles.** It cuts the current wait short,
//    debounce or backoff, and waits until nothing is owed. Debounces are skipped while it
//    waits; a pass that asks for a backoff ends the flush rather than being hastened again,
//    because a second attempt at a refusing store is a second failure that lengthens its
//    backoff.
//  - **Cancel and stop are the owner's.** `stop()` cancels the drainer and waits for the pass
//    in flight; nothing owed is kept.
//
//  Not `DeliveryLane` (BBEvents), which is a bounded FIFO of ELEMENTS, each delivered once, in
//  order, by a drainer that lives as long as the lane: a lane per destination. Here nothing is
//  queued but the fact that work is owed, and the drainer exists only while it is.

/// Marks work as owed and runs it on its owner, one pass at a time, until nothing is owed.
package final class DrainLane: Sendable {

  private enum Wait {
    case debounce(Duration)
    case backoff(Duration)

    var isBackoff: Bool {
      if case .backoff = self { return true }
      return false
    }
  }

  private enum Step {
    case pass
    case wait(Task<Void, Never>)
    case done
  }

  private struct State {
    var dirty = false
    /// The wait owed before the next pass, decided by the marks made since the last one.
    var wait: Wait?
    var drainer: Task<Void, Never>?
    /// Bumped by every start and every cancel, so a drainer that has been canceled stops at
    /// its next step and never clears a successor's handle.
    var generation: UInt64 = 0
    /// The wait in progress. Canceled to cut it short.
    var timer: Task<Void, Never>?
    /// Flushes in progress. While any is, a debounce is skipped.
    var flushing = 0
    /// Flushes waiting for the lane to settle.
    var settled: [OnceContinuation<Void>] = []

    mutating func releaseFlushes() -> [OnceContinuation<Void>] {
      defer { settled = [] }
      return settled
    }
  }

  private let state = Locked(State())
  private let clock: any Clock<Duration>

  /// - Parameter clock: what a debounce and a backoff wait on. A test passes one it drives.
  package init(clock: any Clock<Duration> = ContinuousClock()) {
    self.clock = clock
  }

  /// Released with its owner, the drainer goes with it.
  deinit {
    let released = state.withLock { state -> [OnceContinuation<Void>] in
      state.drainer?.cancel()
      return Self.reset(&state)
    }
    for flush in released { flush.resume(returning: ()) }
  }

  /// Whether a drainer is running: a pass, a wait before one, or a pass owed.
  package var isDraining: Bool {
    state.withLock { $0.drainer != nil }
  }

  /// How many flushes are waiting for the lane to settle. For a test to wait on.
  var waitingFlushes: Int {
    state.withLock { $0.settled.count }
  }

  /// Marks work as owed, and starts a drainer on `owner` if none is running.
  ///
  /// - Parameters:
  ///   - delay: how long the next pass waits for more marks to ride along. A mark made while
  ///     a wait is in progress joins it; the first mark after a pass decides the next wait.
  ///   - pass: one pass over what is owed, on `owner`. Used by the drainer this mark starts;
  ///     a drainer already running keeps the pass it was started with.
  package func markDirty<Owner: Actor>(
    on owner: Owner,
    after delay: Duration = .zero,
    _ pass: @escaping @Sendable (isolated Owner) async -> Void
  ) {
    mark(on: owner, wait: delay > .zero ? .debounce(delay) : nil, pass)
  }

  /// Marks work as owed again after a pass whose write was refused, to be retried after
  /// `delay`. A flush does not wait for this wait; see the file header.
  package func retry<Owner: Actor>(
    on owner: Owner,
    after delay: Duration,
    _ pass: @escaping @Sendable (isolated Owner) async -> Void
  ) {
    mark(on: owner, wait: .backoff(delay), pass)
  }

  /// Cuts the current wait short and waits until nothing is owed, or until a pass asks to
  /// back off. Returns at once when nothing is running. A canceled caller stops waiting.
  package func flush() async {
    let waiter: OnceContinuation<Void>? = state.withLock { state in
      guard state.drainer != nil else { return nil }
      state.flushing += 1
      state.timer?.cancel()
      let waiter = OnceContinuation<Void>()
      state.settled.append(waiter)
      return waiter
    }
    guard let waiter else { return }
    await withTaskCancellationHandler {
      // `try?`: the handle is only ever resumed with a value, or by the cancellation below.
      try? await waiter.value()
    } onCancel: {
      waiter.resume(returning: ())
    }
    state.withLock { $0.flushing -= 1 }
  }

  /// Drops what is owed and cancels the drainer, without waiting for a pass in flight.
  package func cancel() {
    let released = state.withLock { state in
      state.drainer?.cancel()
      return Self.reset(&state)
    }
    for flush in released { flush.resume(returning: ()) }
  }

  /// Drops what is owed, cancels the drainer, and waits for a pass in flight to return.
  package func stop() async {
    let (drainer, released) = state.withLock { state in
      let drainer = state.drainer
      drainer?.cancel()
      return (drainer, Self.reset(&state))
    }
    for flush in released { flush.resume(returning: ()) }
    await drainer?.value
  }

  // MARK: - The drainer

  private func mark<Owner: Actor>(
    on owner: Owner,
    wait: Wait?,
    _ pass: @escaping @Sendable (isolated Owner) async -> Void
  ) {
    state.withLock { state in
      state.dirty = true
      // A wait in progress is joined, not extended. Otherwise the first mark since the last
      // pass decides the wait, and a backoff outranks a debounce.
      if state.timer == nil, let wait {
        if state.wait == nil || (wait.isBackoff && state.wait?.isBackoff == false) {
          state.wait = wait
        }
      }
      guard state.drainer == nil else { return }
      state.generation &+= 1
      let generation = state.generation
      // Created inside the lock, so the drainer's first step finds its own handle stored.
      state.drainer = Task { [weak self, weak owner] in
        guard let owner else {
          self?.abandon(generation: generation)
          return
        }
        await Self.drain(on: owner, pass) { [weak self] in
          self?.next(generation) ?? .done
        }
      }
    }
  }

  /// Releases idle state and any waiting flushes when `owner` deallocated before the drainer
  /// started running on it.
  private func abandon(generation: UInt64) {
    let released = state.withLock { state -> [OnceContinuation<Void>] in
      guard state.generation == generation else { return [] }
      return Self.reset(&state)
    }
    for flush in released { flush.resume(returning: ()) }
  }

  /// The drainer's loop, isolated to the owner, so its last step (finding nothing owed and
  /// clearing the handle) cannot interleave with a mark the owner makes.
  private static func drain<Owner: Actor>(
    on owner: isolated Owner,
    _ pass: @Sendable (isolated Owner) async -> Void,
    next: @Sendable () -> Step
  ) async {
    while true {
      switch next() {
      case .done:
        return
      case .wait(let timer):
        await timer.value
      case .pass:
        await pass(owner)
      }
    }
  }

  private func next(_ generation: UInt64) -> Step {
    let (step, released): (Step, [OnceContinuation<Void>]) = state.withLock { state in
      guard state.generation == generation else { return (.done, []) }
      state.timer = nil
      guard state.dirty else {
        state.drainer = nil
        state.wait = nil
        return (.done, state.releaseFlushes())
      }
      if let wait = state.wait, wait.isBackoff || state.flushing == 0 {
        state.wait = nil
        let duration: Duration
        switch wait {
        case .debounce(let delay), .backoff(let delay): duration = delay
        }
        let clock = self.clock
        let timer = Task {
          // Cancellation is the only error a clock's sleep throws, and it means "cut short".
          do { try await clock.sleep(for: duration) } catch {}
        }
        state.timer = timer
        // A flush waits for what is owed now, not for a backoff to run out.
        return (.wait(timer), wait.isBackoff ? state.releaseFlushes() : [])
      }
      state.wait = nil
      state.dirty = false
      return (.pass, [])
    }
    for flush in released { flush.resume(returning: ()) }
    return step
  }

  /// Back to idle: nothing owed, no drainer, no wait. Returns the flushes to release.
  private static func reset(_ state: inout State) -> [OnceContinuation<Void>] {
    state.generation &+= 1
    state.drainer = nil
    state.timer?.cancel()
    state.timer = nil
    state.dirty = false
    state.wait = nil
    return state.releaseFlushes()
  }
}
