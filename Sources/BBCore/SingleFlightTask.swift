//  SingleFlightTask
//  At most one task at a time, started on demand, whose handle clears ON ITS OWNER'S
//  ISOLATION in the same step as its body returns.
//
//  `OwnedTask` clears its handle once the body has returned and the task has left the owner.
//  For a loop that runs for the life of a service that gap does not matter. For work started
//  on demand it does: in the gap the owner is free, and work arriving there finds a task that
//  is apparently still running and starts nothing: a tunnel exit reported while the previous
//  reconnect is unwinding starts no reconnect, and the tunnel stays down; a retry pressed as a
//  start attempt finishes is ignored. Written by hand, the fix is a bare `Task?`, a generation
//  counter and a `defer` that clears the handle if it is still its own, in every owner.
//
//  Here the body is handed its owner as an `isolated` parameter, so it runs on the owner, and
//  the handle is cleared by a synchronous call in the same isolated function, straight after
//  the body returns and before the owner can run anything else. `isRunning`, read on the owner,
//  is never true for a body that has finished. The main-actor overload does the same inside a
//  main-actor task.
//
//  `then` runs on the owner once the handle has cleared, unless a newer body has started on
//  this task since. It is for a report that must see the owner idle: an HTTP listener that died
//  is reported by code that asks whether the listener is running.
//
//  Otherwise the doors are `OwnedTask`'s: `stop()` cancels and waits, `cancel()` is for a
//  synchronous caller or for the body itself, and a body that was canceled and replaced never
//  clears its successor's handle. `OwnedTaskPolicyTests` refuses a stored bare `Task`.

package final class SingleFlightTask: Sendable {

  private struct State {
    var task: Task<Void, Never>?
    /// Bumped on every start, so a body that finishes after it was replaced cannot clear its
    /// successor's handle, and does not run its `then`.
    var generation: UInt64 = 0
  }

  private let state = Locked(State())

  package init() {}

  /// Released with its owner, the task goes with it.
  deinit {
    state.withLock { $0.task?.cancel() }
  }

  /// Whether a body started here is still running. False before the first start, after a
  /// `cancel`, and from the moment a body returns.
  package var isRunning: Bool {
    state.withLock { $0.task != nil }
  }

  /// Starts `body` on `owner` unless a body is already running.
  ///
  /// - Parameters:
  ///   - owner: held weakly until the body starts, and for the body's duration after that.
  ///   - then: runs on `owner` after the handle has cleared, unless a newer body has started.
  /// - Returns: whether a body was started.
  @discardableResult
  package func runIfIdle<Owner: Actor>(
    on owner: Owner,
    _ body: @escaping @Sendable (isolated Owner) async -> Void,
    then: (@Sendable (isolated Owner) async -> Void)? = nil
  ) -> Bool {
    // Created inside the lock, so a body that returns at once cannot reach `finish` before
    // its handle has been stored.
    state.withLock { state in
      guard state.task == nil else { return false }
      state.generation &+= 1
      let generation = state.generation
      state.task = Task { [weak self, weak owner] in
        let finish: @Sendable () -> Bool = { [weak self] in self?.finish(generation) ?? false }
        guard let owner else {
          _ = finish()
          return
        }
        await Self.perform(on: owner, body, then: then, finish: finish)
      }
      return true
    }
  }

  /// Starts `body` on the main actor unless a body is already running.
  ///
  /// - Returns: whether a body was started.
  @MainActor
  @discardableResult
  package func runIfIdle(_ body: @escaping @MainActor () async -> Void) -> Bool {
    state.withLock { state in
      guard state.task == nil else { return false }
      state.generation &+= 1
      let generation = state.generation
      state.task = Task { @MainActor [weak self] in
        await body()
        _ = self?.finish(generation)
      }
      return true
    }
  }

  /// Waits for the running body, if any, to return, without canceling it.
  package func wait() async {
    let task = state.withLock { $0.task }
    await task?.value
  }

  /// Cancels the running body, if any, without waiting for it, and frees the slot at once.
  package func cancel() {
    state.withLock { state in
      state.task?.cancel()
      state.task = nil
    }
  }

  /// Cancels the running body and waits for it to return.
  package func stop() async {
    let task = state.withLock { state in
      let task = state.task
      task?.cancel()
      state.task = nil
      return task
    }
    await task?.value
  }

  /// The body and the clear, in one function isolated to the owner: nothing else on the owner
  /// runs between the body's return and the handle clearing.
  private static func perform<Owner: Actor>(
    on owner: isolated Owner,
    _ body: @Sendable (isolated Owner) async -> Void,
    then: (@Sendable (isolated Owner) async -> Void)?,
    finish: @Sendable () -> Bool
  ) async {
    await body(owner)
    guard finish() else { return }
    await then?(owner)
  }

  /// Clears the handle if it still belongs to `generation`. True when it did, or when the slot
  /// was emptied by a cancel nothing has followed: in both cases no newer body is running.
  private func finish(_ generation: UInt64) -> Bool {
    state.withLock { state in
      guard state.generation == generation else { return false }
      state.task = nil
      return true
    }
  }
}
