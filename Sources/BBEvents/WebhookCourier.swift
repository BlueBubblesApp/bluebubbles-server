//  WebhookCourier
//  One delivery attempt to one webhook, the pause for a webhook that keeps failing, and the
//  alert that says so.
//
//  Shared by every webhook lane, and holding no reference back to `WebhookSink`, so a lane
//  can finish what it accepted after the sink is gone. The failure streak it acts on is the
//  tracker's (`WebhookDeliveryTracker`), not a copy: the row in the settings list, the alert
//  and the breaker all read one counter, so none of them can disagree with another, and a
//  successful test send, which resets the streak, closes the breaker as well.
//
//  See `docs/EVENTS.md`.

import BBCore
import BBDiagnostics
import BBHTTPClient
import Foundation
import Logging

// MARK: - The breaker

/// When a webhook that keeps failing is tried again.
///
/// Without one, an endpoint that is down costs its whole timeout on every event, for ever: a
/// socket held open, a log line, and a lane that falls further behind. After `opensAfter`
/// consecutive failures the webhook is PAUSED: events that arrive while it is paused are not
/// sent, and are counted. The first event after the pause is sent as a probe. A probe that
/// succeeds closes the breaker; one that fails pauses it again for twice as long, up to
/// `maximumPause`.
///
/// Events in a pause are DISCARDED rather than held, and that is the existing contract
/// rather than a new loss: an event sent to an endpoint that is down fails and is not retried
/// either way. Holding them would instead hand a recovering endpoint a backlog of stale
/// events, which for a consumer that acts on what it receives is worse than the gap.
///
/// It opens on the same count the alert fires on, so the alert can say what is happening at
/// the moment it is raised: this webhook is paused, and nothing else is affected.
package struct WebhookBreaker: Sendable, Equatable {
  package let opensAfter: Int
  package let initialPause: Duration
  package let maximumPause: Duration

  package init(opensAfter: Int, initialPause: Duration, maximumPause: Duration) {
    self.opensAfter = max(1, opensAfter)
    self.initialPause = initialPause
    self.maximumPause = maximumPause
  }

  /// Ten failures, then 30 seconds, doubling to 10 minutes. Ten is the alert's threshold.
  /// Thirty seconds is longer than the transport's own timeout, so a paused webhook costs at
  /// most one request in each pause; ten minutes is how long a webhook that has recovered
  /// can wait for its first probe.
  package static let standard = WebhookBreaker(
    opensAfter: 10, initialPause: .seconds(30), maximumPause: .seconds(600))

  /// How long a webhook with this many consecutive failures is paused for, or nil when it is
  /// not paused at all.
  package func pause(afterConsecutiveFailures failures: Int) -> Duration? {
    guard failures >= opensAfter else { return nil }
    let doublings = min(failures - opensAfter, 30)
    let seconds = initialPause.seconds * Double(1 << doublings)
    return .seconds(min(seconds, maximumPause.seconds))
  }

  /// When the pause recorded in `state` ends, or nil when `state` does not pause `url`.
  package func resumes(after state: WebhookDeliveryState?, for url: String) -> Date? {
    guard let state, state.url == url, state.outcome.isFailure,
      let pause = pause(afterConsecutiveFailures: state.consecutiveFailures)
    else { return nil }
    return state.at.addingTimeInterval(pause.seconds)
  }
}

// MARK: - The courier

final class WebhookCourier: Sendable {

  /// One event for one webhook, with the target as it was when the event was queued.
  struct Delivery: Sendable {
    let event: ServerEvent
    let target: WebhookTarget
  }

  /// What happened to a webhook in the current episode: reported, and reset, when it
  /// delivers again.
  private struct Episode: Sendable {
    var alerted = false
    /// Not attempted because the webhook was paused.
    var skipped = 0
    /// Discarded because its lane was full.
    var dropped = 0
  }

  private let negotiator: CodecNegotiator
  private let transport: any HTTPTransport
  private let logger: Logger
  private let alerts: (any AlertRaising)?
  private let deliveries: WebhookDeliveryTracker
  private let breaker: WebhookBreaker
  private let clock: any BBClock
  private let attemptTimeout: Duration
  private let episodes = Locked<[Int64: Episode]>([:])

  init(
    negotiator: CodecNegotiator, transport: any HTTPTransport, logger: Logger,
    alerts: (any AlertRaising)?, deliveries: WebhookDeliveryTracker, breaker: WebhookBreaker,
    clock: any BBClock, attemptTimeout: Duration
  ) {
    self.negotiator = negotiator
    self.transport = transport
    self.logger = logger
    self.alerts = alerts
    self.deliveries = deliveries
    self.breaker = breaker
    self.clock = clock
    self.attemptTimeout = attemptTimeout
  }

  /// Sends one event to one webhook, unless the webhook is paused.
  func attempt(_ delivery: Delivery) async {
    let (event, target) = (delivery.event, delivery.target)
    let last = await deliveries.state(for: target.id)
    if let resumes = breaker.resumes(after: last, for: target.url), clock.now < resumes {
      episodes.withLock { $0[target.id, default: Episode()].skipped += 1 }
      logger.trace(
        "Webhook paused; event not sent",
        metadata: [
          "url": .string(Redaction.url(target.url)),
          "event": .string(event.name.rawValue),
        ])
      return
    }

    let started = ContinuousClock.now
    do {
      // The same call the test send makes. A separate implementation here would mean
      // "Send Test" could pass while real delivery was broken.
      try await withTimeout(attemptTimeout) { [negotiator, transport] in
        try await WebhookDelivery.send(
          event, to: target, negotiator: negotiator, transport: transport,
          projection: .notification
        )
      }
      await deliveries.record(
        id: target.id, url: target.url, event: event.name.rawValue, outcome: .delivered,
        at: clock.now
      )
      // The URL is redacted before it reaches a log, here and below: clients routinely
      // register webhook URLs with the server password in the query string.
      logger.debug(
        "Webhook delivered",
        metadata: [
          "url": .string(Redaction.url(target.url)),
          "event": .string(event.name.rawValue),
          "ms": .stringConvertible((ContinuousClock.now - started).milliseconds),
        ])
      recovered(target)
    } catch {
      await failed(event, to: target, error: error, after: ContinuousClock.now - started)
    }
  }

  /// A full lane discarded the oldest event queued for `target`. Said once per episode.
  func noteDrop(for target: WebhookTarget) {
    let first = episodes.withLock { episodes -> Bool in
      episodes[target.id, default: Episode()].dropped += 1
      return episodes[target.id]?.dropped == 1
    }
    guard first else { return }
    logger.warning(
      "A webhook is not keeping up; its oldest queued events are being dropped",
      metadata: [
        "url": .string(Redaction.url(target.url)),
        "capacity": .stringConvertible(EventBus.laneCapacity),
      ])
  }

  /// Drops episode and delivery-tracker state for every webhook id not in `ids`.
  func pruneDeleted(keeping ids: Set<Int64>) async {
    episodes.withLock { episodes in
      for id in episodes.keys where !ids.contains(id) { episodes[id] = nil }
    }
    await deliveries.retainOnly(ids)
  }

  private func recovered(_ target: WebhookTarget) {
    guard let episode = episodes.withLock({ $0.removeValue(forKey: target.id) }),
      episode.skipped > 0 || episode.dropped > 0
    else { return }
    logger.warning(
      "A webhook is answering again; events were lost while it was not",
      metadata: [
        "url": .string(Redaction.url(target.url)),
        "skippedWhilePaused": .stringConvertible(episode.skipped),
        "droppedFromQueue": .stringConvertible(episode.dropped),
      ])
  }

  private func failed(
    _ event: ServerEvent, to target: WebhookTarget, error: any Error, after elapsed: Duration
  ) async {
    let reason = WebhookDeliveryState.reason(for: error)
    let count = await deliveries.record(
      id: target.id, url: target.url, event: event.name.rawValue, outcome: .failed(reason),
      at: clock.now
    )
    let pause = breaker.pause(afterConsecutiveFailures: count)

    logger.debug(
      "Webhook dispatch failed",
      metadata: [
        "url": .string(Redaction.url(target.url)),
        "event": .string(event.name.rawValue),
        "failures": .stringConvertible(count),
        "ms": .stringConvertible(elapsed.milliseconds),
        "reason": .string(reason),
        "pausedForSeconds": .stringConvertible(pause?.seconds ?? 0),
      ])

    guard count >= breaker.opensAfter, let pause else { return }
    let firstInEpisode = episodes.withLock { episodes -> Bool in
      guard episodes[target.id]?.alerted != true else { return false }
      episodes[target.id, default: Episode()].alerted = true
      return true
    }
    guard firstInEpisode else { return }

    // The alert is what the person sees; this is what the log says at the same moment.
    logger.warning(
      "Webhook is failing persistently; pausing it",
      metadata: [
        "url": .string(Redaction.url(target.url)),
        "failures": .stringConvertible(count),
        "pausedForSeconds": .stringConvertible(pause.seconds),
      ])
    await alerts?.raise(
      UserAlert(
        severity: .warning,
        title: "A webhook has stopped responding",
        body: "\(Redaction.url(target.url)) has failed \(count) times in a row, so it is "
          + "paused and tried again at a growing interval until it answers. Other webhooks "
          + "are not affected.",
        source: .webhookAlerts,
        diagnostics: Diagnostics(
          code: "webhook.persistent_failure",
          domain: .webhookDiagnostics,
          underlyingDescription: String(describing: error),
          context: [
            "url": .string(Redaction.url(target.url)),
            "consecutive_failures": .int(count),
          ]
        ),
        actions: [.openSettings(.webhooks)],
        dedupeKey: .webhookFailure(target.id)
      )
    )
  }
}
