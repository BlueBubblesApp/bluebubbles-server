//  Broadcaster
//  One value fanned out to every follower, with a stated answer for a follower that falls
//  behind.
//
//  Every stream a page or a service follows (settings changes, alerts, the access-control
//  state, webhook outcomes, the log) is the same three lines: a dictionary of continuations, a
//  `yield` to each, and an `onTermination` that removes one. What differed was the buffer, and
//  the default buffer is `.unbounded`: a follower that stopped reading (a window left open on a
//  stalled task) held every change made after it, for as long as the process ran.
//
//  Bounding it is not one decision, because the elements are not one kind of thing, so the
//  policy is declared per broadcaster and never defaulted:
//
//  - `.latest`: each element is the whole state. A follower that fell behind needs the
//    newest and nothing before it.
//  - `.coalescing`: each element is a CHANGE, and keeping only the newest would lose the
//    others. `SettingsChange` names the keys that moved; a follower that missed three changes
//    must still hear about every key, so what it has not read is merged into one element (the
//    union of the keys) rather than queued or dropped.
//  - `.newest(capacity, dropped:)`: each element stands alone and cannot be merged (an alert,
//    a log line). Up to `capacity` are held per follower, the oldest go first, and the number
//    lost is reported when the follower next reads, once per episode rather than once per
//    drop.
//
//  A follower is released with its stream: the broadcaster holds each one weakly, so a stream
//  dropped without being canceled does not leave an entry behind.

import Foundation

/// Fans each element out to every current follower, holding at most a bounded backlog for each.
package final class Broadcaster<Element: Sendable>: Sendable {

  /// What a follower that has not read yet is left holding. See the file comment.
  package enum Backlog: Sendable {
    /// Only the newest element.
    case latest
    /// One element: what was pending, merged with what arrived.
    case coalescing(@Sendable (_ pending: Element, _ arrived: Element) -> Element)
    /// Up to `capacity` elements, oldest dropped first. `dropped` is told how many were lost
    /// when the follower catches up; nil when losing one is not worth saying (a log viewer,
    /// whose report would itself be a log line).
    case newest(Int, dropped: (@Sendable (_ count: Int) -> Void)?)
  }

  private struct Entry: Sendable {
    weak var follower: Follower?
  }

  private let backlog: Backlog
  private let followers = Locked<[ObjectIdentifier: Entry]>([:])

  package init(_ backlog: Backlog) {
    self.backlog = backlog
  }

  /// A stream of every element sent from now on.
  package func stream() -> AsyncStream<Element> {
    follow(Follower(backlog: backlog, pending: []))
  }

  /// A stream that opens with `initial`, then every element sent from now on.
  ///
  /// For a snapshot whose producer already knows the answer: a follower that waited for the
  /// next send would show nothing until something changed. `initial` is the follower's
  /// backlog from the start, so a send before the first read is applied to it under the
  /// policy rather than queued behind it.
  package func stream(startingWith initial: Element) -> AsyncStream<Element> {
    follow(Follower(backlog: backlog, pending: [initial]))
  }

  private func follow(_ follower: Follower) -> AsyncStream<Element> {
    followers.withLock { $0[ObjectIdentifier(follower)] = Entry(follower: follower) }
    // `unfolding` rather than a continuation, because the buffer is ours: AsyncStream's own
    // policies can keep the newest or the oldest, never merge. The closure is the only
    // strong reference to the follower, so releasing the stream releases it.
    return AsyncStream(unfolding: { await follower.next() })
  }

  /// Hands `element` to every follower. Never waits: a follower that is not reading has it
  /// added to its backlog under the policy.
  package func send(_ element: Element) {
    for follower in live() { follower.offer(element) }
  }

  /// Whether anyone is following, for a producer whose work is only worth doing for a reader.
  package var hasFollowers: Bool { !live().isEmpty }

  /// How many streams are being followed.
  package var followerCount: Int { live().count }

  /// Ends every stream and lets go of its follower. A follower that is waiting gets the end
  /// at once; one with a backlog reads it first. A stream asked for afterward follows anew.
  package func finish() {
    let ended = followers.withLock { entries in
      defer { entries.removeAll() }
      return entries.values.compactMap(\.follower)
    }
    for follower in ended { follower.end() }
  }

  /// The followers still held by a stream, with the released ones pruned.
  private func live() -> [Follower] {
    followers.withLock { entries in
      entries = entries.filter { $0.value.follower != nil }
      return entries.values.compactMap(\.follower)
    }
  }

  // MARK: - One follower

  private final class Follower: Sendable {

    private struct State: Sendable {
      var backlog: [Element] = []
      var waiter: CheckedContinuation<Element?, Never>?
      var ended = false
      /// Lost since the follower last read: reported, and reset, when it next does.
      var dropped = 0
    }

    private let policy: Backlog
    private let state: Locked<State>

    init(backlog: Backlog, pending: [Element]) {
      self.policy = backlog
      self.state = Locked(State(backlog: pending))
    }

    func offer(_ element: Element) {
      let waiter: CheckedContinuation<Element?, Never>? = state.withLock { state in
        guard !state.ended else { return nil }
        if let waiter = state.waiter {
          state.waiter = nil
          return waiter
        }
        switch policy {
        case .latest:
          state.backlog = [element]
        case .coalescing(let merge):
          state.backlog = [state.backlog.first.map { merge($0, element) } ?? element]
        case .newest(let capacity, _):
          state.backlog.append(element)
          let excess = state.backlog.count - max(1, capacity)
          if excess > 0 {
            state.backlog.removeFirst(excess)
            state.dropped += excess
          }
        }
        return nil
      }
      // Outside the lock: resuming runs the follower's task.
      waiter?.resume(returning: element)
    }

    func end() {
      let waiter = state.withLock { state -> CheckedContinuation<Element?, Never>? in
        state.ended = true
        defer { state.waiter = nil }
        return state.waiter
      }
      waiter?.resume(returning: nil)
    }

    func cancel() {
      let waiter = state.withLock { state -> CheckedContinuation<Element?, Never>? in
        state.ended = true
        state.backlog.removeAll()
        defer { state.waiter = nil }
        return state.waiter
      }
      waiter?.resume(returning: nil)
    }

    func next() async -> Element? {
      await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<Element?, Never>) in
          let (ready, dropped) = state.withLock { state -> (Element??, Int) in
            let dropped = state.dropped
            state.dropped = 0
            // Checked BEFORE the backlog and under the same lock `onCancel` takes: a
            // canceled follower stops at once rather than draining buffered items, and a
            // cancel that landed before parking is never lost.
            if Task.isCancelled {
              state.ended = true
              state.backlog.removeAll()
              return (.some(nil), dropped)
            }
            if !state.backlog.isEmpty { return (.some(state.backlog.removeFirst()), dropped) }
            if state.ended {
              return (.some(nil), dropped)
            }
            state.waiter = continuation
            return (nil, dropped)
          }
          if dropped > 0, case .newest(_, let report?) = policy { report(dropped) }
          if let ready { continuation.resume(returning: ready) }
        }
      } onCancel: {
        cancel()
      }
    }
  }
}
