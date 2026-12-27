//  OneAtATime
//  An async mutex: operations run one at a time, in the order they arrive, each holding its
//  turn across its own suspensions.
//
//  For two kinds of work. Work that is correct when overlapped but costs twice as much, such
//  as two passes over the same address book reading one spinning disk. And work that is NOT
//  correct when overlapped because its own awaits split a read from the write that depends on
//  it: a settings write stages a secret's previous value, suspends on the database, then
//  commits or rolls back, and a second write landing in that suspension recorded the first
//  write's value as its "previous", so the first one's rollback clobbered it. An actor alone
//  does not prevent that; it releases at every `await`.
//
//  The operation runs on the CALLER's isolation (`isolation`), so an actor serializing its own
//  methods reads and writes its own state inside the turn as ordinary code, and the turn is
//  handed on synchronously as the operation returns. A queue of handles rather than a spin: a
//  `while busy { await Task.yield() }` would work under rare contention and burns a core while
//  it waits.
//
//  A caller canceled while waiting leaves without running and the next waiter takes its place.
//  A caller that has its turn is not interrupted: canceling a half-run operation is the
//  operation's business.

package final class OneAtATime: Sendable {

  private struct State: Sendable {
    var busy = false
    var waiting: [OnceContinuation<Void>] = []
  }

  private let state = Locked(State())

  package init() {}

  /// Waits for the turn, runs `operation` on the caller's isolation, and hands the turn on.
  ///
  /// - Throws: `CancellationError` if the caller is canceled while waiting, and whatever
  ///   `operation` throws.
  package func run<T>(
    isolation: isolated (any Actor)? = #isolation,
    _ operation: () async throws -> T
  ) async throws -> T {
    try await claim()
    defer { release() }
    return try await operation()
  }

  private func claim() async throws {
    let turn: OnceContinuation<Void>? = state.withLock { state in
      guard state.busy else {
        state.busy = true
        return nil
      }
      let turn = OnceContinuation<Void>()
      state.waiting.append(turn)
      return turn
    }
    guard let turn else { return }
    try await withTaskCancellationHandler {
      try await turn.value()
    } onCancel: {
      turn.resume(throwing: CancellationError())
    }
  }

  /// Hands the turn to the oldest waiter still waiting, or frees it. A handle whose waiter
  /// was canceled refuses the resume, and is skipped. The next waiter inherits `busy` rather
  /// than clearing and re-taking it, so a caller arriving in between cannot jump the queue.
  private func release() {
    let next: OnceContinuation<Void>? = state.withLock { state in
      while !state.waiting.isEmpty {
        let candidate = state.waiting.removeFirst()
        if !candidate.isResolved { return candidate }
      }
      state.busy = false
      return nil
    }
    guard let next else { return }
    // Resumed outside the lock. A waiter canceled between the check and here refuses it, and
    // the turn moves on rather than being lost with it.
    if !next.resume(returning: ()) { release() }
  }
}
