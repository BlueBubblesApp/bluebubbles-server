//  ServiceLane
//  One service's lifecycle operations (start, stop, restart, a supervised retry, a grant
//  delivered), run one at a time in the order they were issued.
//
//  The registry awaits a service's own `start()` with the actor free, so without an order a
//  `stop` or a `restart` landing in that window finds the instance already registered and
//  stops it underneath a start still running, and a supervised retry can overlap either. A lane
//  is the last operation issued for one service; the next waits for it. Lanes are per service,
//  never shared, so a slow start of one service holds nothing but its own stop.
//
//  **Not `OneAtATime`, though it is also a FIFO, because two of its guarantees differ:**
//
//  - **The order is fixed when the call reaches the registry**, in the same synchronous step on
//    the actor. `OneAtATime` orders by when its `claim` runs, which is off the actor, so two
//    operations issued in order (a stop, then the start behind it) could be served the other
//    way round. Here a restart is a stop then a start because nothing can come between them.
//  - **Nothing cancels an operation, queued or running.** Each runs in a task of its own
//    that nothing holds a handle to, so a caller that is canceled cannot drop a queued stop
//    (`stopAll` from a task being torn down still stops everything) and cannot cancel a running
//    one underneath it: a half-run stop is worse than a late one, and the cancellation that
//    reaches a service's `start()` is then only ever the service's own (`CanceledStartTests`).
//    `OneAtATime` drops a waiter that is canceled and runs its operation in the caller's task.
//
//  So the tail is held as the WAIT for the last operation, never as a handle to it: there is
//  nothing here anybody could cancel. `ServiceLaneTests` holds both guarantees.

/// The last lifecycle operation issued for one service.
struct ServiceLane {

  struct Tail: Sendable {
    /// Which operation this is, so its caller clears the tail only if it is still the last.
    let ticket: UInt64
    /// Returns once that operation, and everything issued before it, has finished.
    let finished: @Sendable () async -> Void
  }

  /// Nil once the last operation issued has finished and its caller has resumed.
  var tail: Tail?

  var isIdle: Bool { tail == nil }
}

extension ServiceRegistry {

  /// Runs `operation` once this service's lane is free, and holds the lane until it returns.
  ///
  /// Every lifecycle operation for one service is chained onto the last, which is what makes
  /// "the actor is free while a service starts" safe: a second operation cannot observe the
  /// half-started state because it cannot run yet. The chain is a task that awaits the
  /// previous operation, so nothing here blocks the actor; see `ServiceLane` for why a caller
  /// that is canceled neither drops nor cancels the operation.
  func serialized<T: Sendable>(
    _ id: ServiceIdentifier,
    _ operation: @escaping @Sendable () async -> T
  ) async -> T {
    let previous = slots[id]?.lane.tail
    lastLaneTicket &+= 1
    let ticket = lastLaneTicket
    let task = Task<T, Never> {
      await previous?.finished()
      return await operation()
    }
    slots[id]?.lane.tail = ServiceLane.Tail(ticket: ticket, finished: { _ = await task.value })
    let result = await task.value
    if slots[id]?.lane.tail?.ticket == ticket { slots[id]?.lane.tail = nil }
    return result
  }

  /// The ticket of the last operation issued in `id`'s lane, nil when it is idle: for a test
  /// to see that an operation has been queued behind the one in flight (`@testable`).
  func laneTicket(_ id: ServiceIdentifier) -> UInt64? { slots[id]?.lane.tail?.ticket }

  /// Returns once no lifecycle operation is running or queued in any service's lane.
  ///
  /// The point to wait for instead of an interval. `startAll`, `apply`, `start`, `stop` and
  /// `restart` each return after their own work, but a lane can still hold an operation
  /// somebody else issued: a stop from another task, a supervised attempt, a grant delivered
  /// in the background. A check that "nothing happened" made after a guessed sleep passes on
  /// a slow machine without proving anything; made after this, nothing more is coming from
  /// any lane. A supervisor waiting out its backoff holds no lane, so this does not wait for
  /// an attempt that has not begun: drive the registry's `clock` for that.
  ///
  /// `package`, not `public`: a quiescence point for the composition and the tests, and no
  /// part of the surface a plugin is built against.
  package func settled() async {
    while let busy = slots.values.lazy.compactMap(\.lane.tail).first {
      await busy.finished()
      // The caller that issued an operation clears its lane entry when it resumes, so a
      // finished entry can outlive its task by a turn; give that caller the turn.
      if slots.values.contains(where: { $0.lane.tail?.ticket == busy.ticket }) {
        await Task.yield()
      }
    }
  }
}
