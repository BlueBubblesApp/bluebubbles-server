//  RateLimiter
//  Spacing a burst out without losing any of it.
//
//  The distinction this exists to make is between THROTTLING and DROPPING, which are easy to
//  conflate and are not the same thing:
//
//    - Dropping keeps the FIRST item in a window and discards the rest. Correct for a
//      counter, wrong for state: the last value is the current one, and discarding it
//      leaves every observer holding something stale until the next update happens to fall
//      outside a window.
//    - Coalescing keeps the LAST item and delays it to the interval boundary. Nothing is
//      lost; the intermediate values are simply superseded, which for a position, a typing
//      state or a call status is exactly right.
//
//  FindMy is the case that motivated it. Location updates arrive in bursts (a batch for
//  every device at once) and the reference sleeps 250ms between them inside the
//  handler, which blocks the whole handler and stalls FindMy processing for ten seconds on a
//  forty-device batch. Expressing it as a drop instead loses thirty-nine devices' positions.
//  Coalescing per device delivers every device's latest position, spaced.
//
//  See `docs/EVENTS.md`.

import Foundation

/// Per-key coalescing: emit immediately if the key is idle, otherwise hold the newest value
/// until the interval has elapsed.
///
/// Generic over the value so the same limiter serves events, positions, or anything else
/// where "the latest one wins" is the right reading.
package actor CoalescingRateLimiter<Key: Hashable & Sendable, Value: Sendable> {

  /// Minimum gap between deliveries for one key.
  package let interval: Duration
  /// Upper bound on keys tracked at once. A key can be a chat GUID or a device id and
  /// there is no natural limit on either, so there has to be an artificial one.
  package let capacity: Int

  private struct Pending {
    var value: Value
    /// The timer that emits it. Released with the entry, it is canceled with it.
    let timer: OwnedTask
  }

  private var lastEmitted: [Key: ContinuousClock.Instant] = [:]
  private var pending: [Key: Pending] = [:]
  private let emit: @Sendable (Key, Value) async -> Void

  /// - Parameter emit: Called with each value that survives coalescing. Called at most
  ///   once per `interval` per key, and always with the newest value seen for that key.
  package init(
    interval: Duration,
    capacity: Int = 512,
    emit: @escaping @Sendable (Key, Value) async -> Void
  ) {
    self.interval = interval
    self.capacity = max(1, capacity)
    self.emit = emit
  }

  /// Offers a value.
  ///
  /// Returns once the value has either been emitted or accepted for later emission; it
  /// never blocks for the interval, so a caller in a delivery path is not held up by its
  /// own rate limit.
  package func submit(_ value: Value, for key: Key, now: ContinuousClock.Instant = .now) async {
    // Superseding an already-pending value rather than queueing behind it: the point is
    // that the newest wins, and a queue would deliver stale positions in order.
    if pending[key] != nil {
      pending[key]?.value = value
      return
    }

    if let last = lastEmitted[key], now - last < interval {
      let delay = interval - (now - last)
      let timer = OwnedTask()
      timer.run { [weak self] in
        // `try?`: cancellation is the only error, and the guard below acts on it.
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled else { return }
        await self?.fire(key)
      }
      pending[key] = Pending(value: value, timer: timer)
      return
    }

    lastEmitted[key] = now
    evictIfNeeded()
    await emit(key, value)
  }

  /// Emits whatever is pending for a key, if anything.
  package func flush(_ key: Key) async {
    guard let entry = pending.removeValue(forKey: key) else { return }
    entry.timer.cancel()
    await deliver(entry.value, for: key)
  }

  /// The timer's own flush. The entry is held until the emit returns, so releasing it does
  /// not cancel the task the emit is running in.
  private func fire(_ key: Key) async {
    guard let entry = pending.removeValue(forKey: key) else { return }
    await deliver(entry.value, for: key)
    withExtendedLifetime(entry) {}
  }

  private func deliver(_ value: Value, for key: Key) async {
    lastEmitted[key] = .now
    evictIfNeeded()
    await emit(key, value)
  }

  /// Emits everything pending. Used on shutdown so a held value is not simply lost.
  package func flushAll() async {
    for key in pending.keys { await flush(key) }
  }

  package func cancelAll() {
    for entry in pending.values { entry.timer.cancel() }
    pending.removeAll()
    lastEmitted.removeAll()
  }

  package var pendingCount: Int { pending.count }
  package var trackedKeys: Int { lastEmitted.count }

  /// Forgets the least recently emitted keys.
  ///
  /// Only keys with nothing pending are evicted: dropping one that is holding a value
  /// would lose it, which is the behavior this whole type exists to avoid.
  private func evictIfNeeded() {
    guard lastEmitted.count > capacity else { return }
    let evictable =
      lastEmitted
      .filter { pending[$0.key] == nil }
      .sorted { $0.value < $1.value }
      .map(\.key)
    for key in evictable.prefix(lastEmitted.count - capacity) {
      lastEmitted.removeValue(forKey: key)
    }
  }
}

/// A plain "may I do this again yet?" gate, shared across every caller.
///
/// Distinct from `CoalescingRateLimiter`, which spaces a stream of values we are producing.
/// This guards an ACTION we are about to take against something outside this server, where
/// the answer has to be no for everyone at once, not once per caller.
///
/// The FindMy friends refresh is the case. It reaches Apple through the helper, the server
/// is an ordinary FindMy client as far as Apple is concerned, and any connected client can
/// ask for it. Per-client limiting would multiply the request rate by the number of clients,
/// which is precisely the pressure that gets a client throttled at the far end.
package actor IntervalGate {

  package let interval: Duration
  private let clock: any BBClock
  private var lastPassed: Date?

  package init(interval: Duration, clock: any BBClock = SystemClock()) {
    self.interval = interval
    self.clock = clock
  }

  package enum Decision: Sendable, Equatable {
    case allowed
    /// Refused, with how long until the next attempt would be allowed.
    case tooSoon(retryAfter: Duration)
  }

  /// Consumes the gate if it is open.
  ///
  /// Records the attempt only when it is ALLOWED. Recording refused attempts too would let
  /// a client that polls faster than the interval hold the gate shut forever, which turns
  /// a rate limit into an outage.
  package func attempt() -> Decision {
    let now = clock.now
    guard let last = lastPassed else {
      lastPassed = now
      return .allowed
    }

    let elapsed = now.timeIntervalSince(last)

    // A BACKWARDS CLOCK opens the gate rather than wedging it shut. `clock.now` is
    // wall-clock, because `lastPassedAt` is reported as a real date, and it can step back (an
    // NTP correction after sleep, a date change); a negative elapsed time would keep the gate
    // shut until wall-clock caught up, hours for the FindMy refresh. The worst case this way
    // is one extra call through a gate whose purpose is being polite to a remote service.
    guard elapsed >= 0 else {
      lastPassed = now
      return .allowed
    }

    guard elapsed >= interval.seconds else {
      return .tooSoon(retryAfter: .seconds(interval.seconds - elapsed))
    }
    lastPassed = now
    return .allowed
  }

  /// When the gate last opened, for reporting how stale an answer is.
  package var lastPassedAt: Date? { lastPassed }
}
