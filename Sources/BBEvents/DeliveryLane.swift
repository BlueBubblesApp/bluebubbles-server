//  DeliveryLane
//  One serial, bounded queue and the task that drains it: the unit of isolation between
//  delivery destinations.
//
//  A destination that hangs delays only the lane it is on. That holds at every level that
//  fans out: the bus gives each sink one, `WebhookSink` gives each webhook one, and
//  `NotificationSink` gives each provider one. A sink that awaited all of its destinations per
//  event put them back on one lane between them, and one URL that never answered cost every
//  other webhook its timeout on every event.
//
//  BOUNDED, dropping the OLDEST. `AsyncStream.makeStream` defaults to `.unbounded`, which
//  turns a delivery problem into a memory one: a destination that accepts connections and
//  never answers absorbs one event per timeout while a backfill or a FindMy burst enqueues
//  thousands, each retaining a full payload. The newest are kept because for the state-shaped
//  events (typing, a location, a chat's read state) the newest is the only one worth having,
//  and a consumer this far behind needs to resync rather than to receive the backlog in order.
//  The caller is told about each drop, so it can count and report the episode.
//
//  A lane is finished or canceled by its owner, never just released: its task holds it until
//  the queue is drained, so finishing delivers what was accepted before it.

import BBCore
import Foundation

final class DeliveryLane<Element: Sendable>: Sendable {

  /// What happened to an element offered to the lane.
  enum Admission: Sendable, Equatable {
    case queued
    /// Queued, and the oldest waiting element was discarded to make room.
    case queuedDroppingOldest
    /// The lane is finished or canceled; the element was not taken.
    case closed
  }

  private struct Pending: Sendable {
    /// Accepted and not yet delivered (or given up on).
    var count = 0
    var idle: [CheckedContinuation<Void, Never>] = []
    var canceled = false
  }

  private let continuation: AsyncStream<Element>.Continuation
  private let drain = OwnedTask()
  private let pending = Locked(Pending())

  /// - Parameter deliver: runs once per element, in order, one at a time. Its own deadline
  ///   is its business: a `deliver` that never returns stops this lane and no other.
  init(capacity: Int, deliver: @escaping @Sendable (Element) async -> Void) {
    let (stream, continuation) = AsyncStream.makeStream(
      of: Element.self, bufferingPolicy: .bufferingNewest(capacity))
    self.continuation = continuation
    // A strong capture, deliberately: the lane must outlive its owner's reference until the
    // queue is drained, or finishing it would discard what it had accepted.
    drain.run {
      for await element in stream {
        // Checked here because canceling the task does not empty the stream: the loop is
        // still handed what was buffered.
        guard !self.pending.value.canceled else { return }
        await deliver(element)
        self.completed()
      }
    }
  }

  /// Offers one element. Never waits for delivery.
  @discardableResult
  func enqueue(_ element: Element) -> Admission {
    let open = pending.withLock { state -> Bool in
      guard !state.canceled else { return false }
      state.count += 1
      return true
    }
    guard open else { return .closed }
    switch continuation.yield(element) {
    case .enqueued:
      return .queued
    case .dropped:
      // The dropped element was counted when it was accepted and will never complete.
      completed()
      return .queuedDroppingOldest
    case .terminated:
      completed()
      return .closed
    @unknown default:
      completed()
      return .closed
    }
  }

  /// How many accepted elements have not finished delivering.
  var backlog: Int { pending.value.count }

  /// Suspends until everything accepted so far has been delivered or given up on.
  func settle() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let idle = pending.withLock { state -> Bool in
        guard state.count > 0 else { return true }
        state.idle.append(continuation)
        return false
      }
      if idle { continuation.resume() }
    }
  }

  /// Takes nothing more, and delivers what is already queued.
  func finish() {
    continuation.finish()
  }

  /// Takes nothing more and delivers nothing more. A delivery in progress is canceled; what
  /// was queued is discarded, and anyone settling is released.
  func cancel() {
    let waiters = pending.withLock { state -> [CheckedContinuation<Void, Never>] in
      state.canceled = true
      state.count = 0
      defer { state.idle = [] }
      return state.idle
    }
    continuation.finish()
    drain.cancel()
    for waiter in waiters { waiter.resume() }
  }

  private func completed() {
    let waiters = pending.withLock { state -> [CheckedContinuation<Void, Never>] in
      guard !state.canceled else { return [] }
      state.count -= 1
      guard state.count == 0 else { return [] }
      defer { state.idle = [] }
      return state.idle
    }
    for waiter in waiters { waiter.resume() }
  }
}
