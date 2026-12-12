//  EventBus
//  Fan-out to sinks, with every sink independently optional.
//
//  There is no primary delivery route. A socket-only install, a webhook-only install, and a
//  full FCM install are all first-class, and none of them logs a warning about the sinks it
//  does not have. A missing Firebase config is a configuration, not a defect.
//
//  The property that matters most operationally: one sink failing must not affect another.
//  A webhook endpoint that hangs cannot delay socket delivery, and an FCM outage cannot stop
//  webhooks. Each sink has its own delivery lane (a serial queue with a per-event timeout)
//  so `emit` returns once the event is queued, order is kept per sink, and a slow sink only
//  ever delays itself. A sink that fans out further (`WebhookSink` to each webhook,
//  `NotificationSink` to each provider) gives each of ITS destinations a lane too, so the
//  same holds between two webhooks; see `DeliveryLane`.
//
//  Every registered sink is offered every event, and `accepts` is where a sink declines one.
//  Nothing here suppresses an event for a class of sink: the reference's two push
//  suppressions are Firebase's, and live in `FirebaseProvider.referenceSubscription`.
//
//  See `docs/EVENTS.md`.

import BBCore
import Foundation
import Logging

package struct SinkID: Hashable, Sendable, RawRepresentable, CustomStringConvertible {
  package let rawValue: String
  package init(rawValue: String) { self.rawValue = rawValue }
  package init(_ rawValue: String) { self.rawValue = rawValue }
  package var description: String { rawValue }

  package static let socket = SinkID("socket")
  package static let push = SinkID("push")
  package static let webhook = SinkID("webhook")
  package static let ntfy = SinkID("ntfy")
}

/// One delivery route. Built-ins and anything added later implement the same protocol:
/// `WebhookSink` is written against it rather than being special-cased, so if it cannot
/// express a built-in, it is not good enough. It is the one extension point for delivery; see
/// "Extending delivery" in `docs/EVENTS.md`.
package protocol EventSink: Sendable {
  var id: SinkID { get }
  /// Which payload this sink wants. The socket takes `.full`; everything else takes the
  /// trimmed `.notification` variant.
  var projection: PayloadProjection { get }
  /// Consulted per event, so a webhook subscribed to two event types is not woken for the
  /// other twenty.
  func accepts(_ event: ServerEvent) async -> Bool
  func deliver(_ event: ServerEvent) async throws
  /// Suspends until everything `deliver` handed on has been delivered or given up on.
  ///
  /// For a sink that queues past `deliver` (a lane per webhook, per provider), so that
  /// `EventBus.settle()` and a shutdown wait for the destinations and not only for the
  /// hand-off. A sink that delivers inside `deliver` has nothing to wait for, which is the
  /// default.
  func settle() async
  /// How many events this sink has taken past `deliver` and not yet delivered: what a
  /// shutdown that stops waiting reports as abandoned. Zero by default, for the same reason.
  var backlog: Int { get async }
}

extension EventSink {
  package func settle() async {}
  package var backlog: Int { get async { 0 } }
}

// MARK: - The bus

package actor EventBus {

  private var sinks: [SinkID: any EventSink] = [:]
  /// One per registered sink, drained in order.
  private var lanes: [SinkID: DeliveryLane<ServerEvent>] = [:]
  /// Lanes whose sink was unregistered or replaced, still delivering what they had accepted.
  /// Held so `settle` waits for them too; pruned once they are empty.
  private var retiring: [DeliveryLane<ServerEvent>] = []
  /// Sinks that are losing events, and how many each has lost this episode.
  /// Cleared when the sink delivers again, which is what closes the report.
  private var droppedEvents: [SinkID: Int] = [:]
  private let logger: Logger
  /// Spacing for events that declare a minimum interval (`EventPacing`).
  ///
  /// COALESCING, not dropping. Keeping the first event in each window and discarding the
  /// rest is right for a counter and wrong for state: a FindMy batch covering forty devices
  /// would deliver one position and lose thirty-nine, and the survivor would be the oldest.
  /// Keyed per device, the newest position for each is delivered, spaced.
  ///
  /// One limiter PER INTERVAL. A limiter is built with its interval, so a single one shared
  /// by every rate-limited event would space all of them at whichever interval it happened to
  /// be built with first: a second event declaring a one-second gap would be delivered every
  /// 250 milliseconds because FindMy got there first.
  private var limiters: [Duration: CoalescingRateLimiter<String, ServerEvent>] = [:]
  /// A sink that hangs must not hold a delivery task forever.
  private let deliveryTimeout: Duration
  /// Told the name of every event the bus dispatches, whether or not any sink takes it.
  ///
  /// A tap rather than a sink, and the difference is observable: a sink is a delivery lane,
  /// so a counting sink would make every install look as though its events went somewhere
  /// and the "Event had no sink" line below would never fire again. Called synchronously
  /// and on the bus's own isolation, so it must only count; `ServerMetrics` is the one
  /// observer and hands the name to a lock.
  private var dispatchObserver: (@Sendable (EventName) -> Void)?

  /// No alert center here, deliberately. Delivery failures are LOGGED, never raised: one
  /// failed webhook POST is not worth interrupting anyone over, and the sink itself raises
  /// once a failure becomes persistent: it is the only thing that knows the difference.
  package init(
    logger: Logger = Logger(label: "bluebubbles.events"),
    deliveryTimeout: Duration = .seconds(30)
  ) {
    self.logger = logger
    self.deliveryTimeout = deliveryTimeout
  }

  /// Registering is how a sink becomes active. A sink with no configuration is simply not
  /// registered: not registered-and-disabled, which is what turns "no Firebase" into a
  /// warning state rather than a valid deployment.
  package func register(_ sink: any EventSink) {
    unregister(sink.id)
    sinks[sink.id] = sink

    // Bounded, dropping the oldest: see `DeliveryLane`. Each drop is counted and reported,
    // which is the part the operator has no way to learn.
    lanes[sink.id] = DeliveryLane(capacity: Self.laneCapacity) {
      [weak self, logger, deliveryTimeout] event in
      await Self.deliver(event, to: sink, timeout: deliveryTimeout, logger: logger)
      await self?.noteDelivered(on: sink.id)
    }
    logger.debug(
      "Event sink registered",
      metadata: [
        "sink": .string(sink.id.rawValue),
        "sinks": .stringConvertible(lanes.count),
      ])
  }

  /// Stops routing to a sink. Anything already queued for it is still delivered: the lane
  /// is finished, not canceled, so an event accepted before the unregister is not lost.
  package func unregister(_ id: SinkID) {
    sinks.removeValue(forKey: id)
    retiring.removeAll { $0.backlog == 0 }
    guard let lane = lanes.removeValue(forKey: id) else { return }
    lane.finish()
    if lane.backlog > 0 { retiring.append(lane) }
  }

  package var activeSinks: [SinkID] { Array(sinks.keys).sorted { $0.rawValue < $1.rawValue } }

  /// Fan out one event.
  ///
  /// Returns once the event is queued on every lane: not when it is delivered. Delivery
  /// latency is a sink's problem, never the caller's; a test that needs to observe delivery
  /// calls `settle()`.
  /// - Parameter now: The instant to rate-limit against. Injectable because the alternative
  ///   is asserting on real elapsed time, and under a loaded test run two back-to-back
  ///   emits can genuinely fall more than the interval apart, which makes the rate-limit
  ///   test fail intermittently for reasons that have nothing to do with the rate limit.
  package func emit(
    _ event: ServerEvent,
    rateLimitKey: String? = nil,
    now: ContinuousClock.Instant = .now
  ) async {
    if let interval = EventPacing.minimumInterval(for: event.name) {
      // Keyed per chat or device where one is available, so a busy one cannot starve a
      // quiet one and a burst across many is not coalesced into one.
      let key = "\(event.name.rawValue)|\(rateLimitKey ?? "")"
      await limiter(for: interval).submit(event, for: key, now: now)
      return
    }

    fanOut(event)
  }

  /// Suspends until every queued event has been delivered or has timed out, on the bus's
  /// lanes and on each sink's own.
  ///
  /// For tests, and for shutdown through `flushPending(within:)`, which bounds it. Not for
  /// the request path.
  package func settle() async {
    for lane in Array(lanes.values) + retiring { await lane.settle() }
    retiring.removeAll { $0.backlog == 0 }
    for sink in Array(sinks.values) { await sink.settle() }
  }

  /// Events accepted and not yet delivered, on the bus's lanes and on each sink's own.
  package func backlog() async -> Int {
    var total = (Array(lanes.values) + retiring).reduce(0) { $0 + $1.backlog }
    for sink in Array(sinks.values) { total += await sink.backlog }
    return total
  }

  /// Built lazily and reused per interval, because it holds the per-key timing state that IS
  /// the rate limit: a new one per call would make every event look like the first.
  func limiter(
    for interval: Duration
  ) -> CoalescingRateLimiter<String, ServerEvent> {
    if let limiter = limiters[interval] { return limiter }
    let created = CoalescingRateLimiter<String, ServerEvent>(
      interval: interval,
      capacity: 2_000
    ) { [weak self] _, event in
      guard let self else { return }
      await self.fanOut(event)
    }
    limiters[interval] = created
    return created
  }

  /// How many events a lane may hold before the oldest are dropped.
  ///
  /// Sized for a burst, not a backlog: a full chat.db backfill or a FindMy sweep can enqueue
  /// hundreds in a moment, and a healthy sink drains those in well under a second. A sink
  /// that is 512 events behind is not slow, it is not delivering, and holding more of them
  /// only turns a delivery problem into a memory one. The per-webhook and per-provider lanes
  /// use the same number, for the same reason.
  static let laneCapacity = 512

  /// Records that a sink fell far enough behind to lose events, and says so ONCE per
  /// episode rather than per event.
  ///
  /// A sink that has stopped draining drops everything from then on, so logging per drop
  /// would bury the line that matters under thousands of copies of itself. The count is
  /// carried so the recovery line can say how much was lost.
  private func noteDrop(on id: SinkID) {
    let previous = droppedEvents[id] ?? 0
    droppedEvents[id] = previous + 1
    if previous == 0 {
      logger.warning(
        "A sink is not keeping up; events are being dropped",
        metadata: [
          "sink": .string(id.rawValue),
          "capacity": .stringConvertible(Self.laneCapacity),
        ])
    }
  }

  /// Called when a lane delivers successfully, to close out a drop episode.
  fileprivate func noteDelivered(on id: SinkID) {
    guard let dropped = droppedEvents.removeValue(forKey: id), dropped > 0 else { return }
    logger.warning(
      "A sink is keeping up again; events were lost while it was behind",
      metadata: [
        "sink": .string(id.rawValue),
        "droppedEvents": .stringConvertible(dropped),
      ])
  }

  /// Installs, or with nil removes, the one dispatch observer. See `dispatchObserver`.
  package func setDispatchObserver(_ observer: (@Sendable (EventName) -> Void)?) {
    dispatchObserver = observer
  }

  /// Queues on every lane. The rate limit is applied before this, never inside.
  private func fanOut(_ event: ServerEvent) {
    dispatchObserver?(event.name)
    var queued = 0
    for (id, lane) in lanes {
      switch lane.enqueue(event) {
      case .queued:
        queued += 1
      case .queuedDroppingOldest:
        // The lane is full: this sink is more than `laneCapacity` events behind.
        queued += 1
        noteDrop(on: id)
      case .closed:
        break
      }
    }
    // Zero lanes is the classic "events go nowhere" state (no socket clients, no
    // webhook, no push configured) and is only ever silent without this line.
    logger.debug(
      queued == 0 ? "Event had no sink" : "Event dispatched",
      metadata: [
        "event": .string(event.name.rawValue),
        "lanes": .stringConvertible(queued),
      ])
  }

  /// One delivery, off the actor: the sink's own work must not hold the bus.
  private static func deliver(
    _ event: ServerEvent, to sink: any EventSink, timeout: Duration, logger: Logger
  ) async {
    guard await sink.accepts(event) else { return }
    let started = ContinuousClock.now
    do {
      try await withTimeout(timeout) {
        try await sink.deliver(event)
      }
      // Trace: each sink already says what it delivered and to whom at debug. This is
      // the bus-level timing, for when a sink is slow rather than failing.
      logger.trace(
        "Sink delivered",
        metadata: [
          "sink": .string(sink.id.rawValue),
          "event": .string(event.name.rawValue),
          "ms": .stringConvertible((ContinuousClock.now - started).milliseconds),
        ])
    } catch {
      // Logged, not raised. A single failed webhook POST is not something to interrupt
      // the user about; the sink itself raises an alert once a failure becomes persistent.
      logger.warning(
        "Sink delivery failed",
        metadata: [
          "sink": .string(sink.id.rawValue),
          "event": .string(event.name.rawValue),
          "ms": .stringConvertible((ContinuousClock.now - started).milliseconds),
          "error": .string(String(describing: error)),
        ])
    }
  }

  /// Delivers anything a rate limit is holding, then waits for the lanes to drain, for at
  /// most `deadline`.
  ///
  /// Called on shutdown so a position held for its interval is not simply lost when the
  /// server stops: that value is the newest one there is. BOUNDED, because the per-event
  /// timeout does not bound a settle: it waits for every queued event on every lane, and a
  /// few hundred events queued for an endpoint that never answers is hours. What is still
  /// queued when the deadline passes is abandoned (left to its lane, not waited for) and
  /// counted in the log.
  ///
  /// - Returns: How many events were still queued when it stopped waiting.
  @discardableResult
  package func flushPending(within deadline: Duration) async -> Int {
    for limiter in limiters.values { await limiter.flushAll() }
    let outcome = await abandoning(after: deadline) { [weak self] in await self?.settle() }
    guard outcome != .finished else { return 0 }
    let abandoned = await backlog()
    logger.warning(
      "Stopped waiting for event delivery; queued events were abandoned",
      metadata: [
        "abandonedEvents": .stringConvertible(abandoned),
        "seconds": .stringConvertible(deadline.seconds),
      ])
    return abandoned
  }
}
