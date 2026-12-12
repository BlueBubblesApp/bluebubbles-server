//  NotificationSink
//  One sink for every notification transport, each on its own lane.
//
//  Firebase and ntfy are the same KIND of thing: a way to reach a phone that is not
//  holding a socket open. One sink, so there is one answer to "which events do I get". ntfy
//  is a Firebase replacement: someone configuring it is leaving Google, not subscribing a
//  URL, so it sits beside Firebase here rather than among the webhooks.
//
//  One sink is not one queue. Each provider has its own `DeliveryLane`, so a transport that
//  hangs delays only itself: called one after the other per event, an FCM request that took
//  its whole timeout would hold every ntfy notification behind it.
//
//  ## What belongs where
//
//  Nothing above a provider decides which events it gets. The bus offers every event, and
//  each provider declares an `EventSubscription`; the reference's two push suppressions are
//  Firebase's own, in `FirebaseProvider.referenceSubscription`, because they are a fact about
//  that transport and not about notifications in general.
//
//  A PROVIDER owns everything about its own transport: encoding, credentials, retries, and
//  **its size limit**. Firebase's 4 KB is Google's number and lives in `FCMSender`; ntfy's is
//  whatever the operator configured; a webhook has none. A single number above this line
//  would be wrong for all three.
//
//  See `docs/EVENTS.md`.

import BBCore
import Foundation
import Logging

/// Which events a provider is willing to receive.
///
/// Declared rather than inherited: silent inheritance is the thing this design keeps
/// replacing. A provider says what it wants.
package enum EventSubscription: Sendable, Equatable {
  /// Everything that reaches the sink.
  case all
  /// Everything except these. The shape a transport wants when it takes the general case
  /// and declines a few: Firebase's default is `.allExcept([.typingIndicator,
  /// .newFindMyLocation])`, and an event type invented later reaches it without anyone
  /// remembering to add it, which is how it behaves today.
  case allExcept(Set<EventName>)
  /// Only these. A `.only` list does NOT pick up a new event type, which is the point: a
  /// transport that enumerated what it wants should not silently start receiving more.
  case only(Set<EventName>)

  package func includes(_ name: EventName) -> Bool {
    switch self {
    case .all: true
    case .allExcept(let names): !names.contains(name)
    case .only(let names): names.contains(name)
    }
  }
}

/// One transport that can deliver a notification.
package protocol NotificationProvider: Sendable {
  /// For logs and for `unregister`. Distinct per transport.
  var providerID: String { get }
  /// What this transport wants. See `EventSubscription`.
  var subscription: EventSubscription { get }
  /// Whether it can send anything at all right now: configured, and with somewhere to send
  /// to. An unconfigured provider is an ordinary state, not a failure.
  var isReady: Bool { get async }
  /// Deliver, or throw. The sink logs and carries on: one dead transport must not stop or
  /// delay the others, which is why each has a lane of its own.
  func send(_ event: ServerEvent) async throws
}

/// The sink the bus sees. Providers are attached as their services start.
///
/// Each provider has its own `DeliveryLane`, so the transports are as independent of each
/// other as the sinks are on the bus: Firebase timing out does not hold an ntfy notification
/// behind it, and the other way round. Per provider, order is kept and the queue is bounded.
package actor NotificationSink: EventSink {

  package nonisolated let id = SinkID.push
  /// The smaller CONTENT shape: participants included, no notion of size. Size is each
  /// provider's own business; see the header.
  package nonisolated let projection = PayloadProjection.notification

  private var providers: [String: any NotificationProvider] = [:]
  private var lanes: [String: DeliveryLane<ServerEvent>] = [:]
  /// Events a full lane discarded, per provider, this episode. Shared with the lanes, which
  /// close the episode when they next deliver.
  private let dropped = Locked<[String: Int]>([:])
  private let logger: Logger

  package init(logger: Logger = Logger(label: "bluebubbles.notifications")) {
    self.logger = logger
  }

  deinit {
    for lane in lanes.values { lane.finish() }
  }

  /// Attached rather than injected, because the services that own the transports start
  /// independently and at different times: Firebase after its credentials load, ntfy after
  /// its settings are read. Re-attaching replaces, so a restart does not double-send: what
  /// the old provider had queued goes to the old provider, and nothing after it does.
  package func attach(_ provider: any NotificationProvider) {
    providers[provider.providerID] = provider
    lanes.removeValue(forKey: provider.providerID)?.finish()
    lanes[provider.providerID] = DeliveryLane(capacity: EventBus.laneCapacity) {
      [logger, dropped] event in
      await Self.send(event, through: provider, logger: logger, dropped: dropped)
    }
    logger.debug(
      "Notification provider attached",
      metadata: ["provider": .string(provider.providerID)])
  }

  /// Delivers nothing more to the provider, after what it already had queued.
  package func detach(providerID: String) {
    providers.removeValue(forKey: providerID)
    lanes.removeValue(forKey: providerID)?.finish()
  }

  package var attachedProviderIDs: Set<String> { Set(providers.keys) }

  package nonisolated func accepts(_ event: ServerEvent) async -> Bool {
    await hasReadyProvider(for: event)
  }

  private func hasReadyProvider(for event: ServerEvent) async -> Bool {
    for provider in providers.values where provider.subscription.includes(event.name) {
      if await provider.isReady { return true }
    }
    return false
  }

  /// Queues the event for every provider subscribed to it, and returns.
  package nonisolated func deliver(_ event: ServerEvent) async throws {
    await fanOut(event)
  }

  package func settle() async {
    for lane in Array(lanes.values) { await lane.settle() }
  }

  package var backlog: Int {
    get async { lanes.values.reduce(0) { $0 + $1.backlog } }
  }

  private func fanOut(_ event: ServerEvent) {
    for (providerID, provider) in providers {
      // A subscription miss is silent: it is configuration working as asked.
      guard provider.subscription.includes(event.name), let lane = lanes[providerID] else {
        continue
      }
      guard lane.enqueue(event) == .queuedDroppingOldest else { continue }
      let first = dropped.withLock { counts -> Bool in
        counts[providerID, default: 0] += 1
        return counts[providerID] == 1
      }
      if first {
        logger.warning(
          "A notification provider is not keeping up; its oldest queued events are being dropped",
          metadata: [
            "provider": .string(providerID),
            "capacity": .stringConvertible(EventBus.laneCapacity),
          ])
      }
    }
  }

  /// The longest one send may take. The bus's per-event timeout bounds `deliver`, which only
  /// queues, so this is what stops a provider that never returns from holding its lane.
  static let sendTimeout: Duration = .seconds(30)

  /// One send, on the provider's own lane. Readiness is read here, at the moment of sending,
  /// rather than when the event was queued.
  private static func send(
    _ event: ServerEvent, through provider: any NotificationProvider, logger: Logger,
    dropped: Locked<[String: Int]>
  ) async {
    // Not ready is the state "notifications stopped" usually turns out to be, so it says so.
    guard await provider.isReady else {
      logger.debug(
        "Notification provider not ready; skipping",
        metadata: [
          "provider": .string(provider.providerID),
          "event": .string(event.name.rawValue),
        ])
      return
    }
    let started = ContinuousClock.now
    do {
      try await withTimeout(sendTimeout) { try await provider.send(event) }
      logger.debug(
        "Notification handed to provider",
        metadata: [
          "provider": .string(provider.providerID),
          "event": .string(event.name.rawValue),
          "ms": .stringConvertible((ContinuousClock.now - started).milliseconds),
        ])
      if let lost = dropped.withLock({ $0.removeValue(forKey: provider.providerID) }) {
        logger.warning(
          "A notification provider is keeping up again; events were lost while it was behind",
          metadata: [
            "provider": .string(provider.providerID),
            "droppedEvents": .stringConvertible(lost),
          ])
      }
    } catch {
      // Logged, not rethrown. A provider that is down must not stop the others, and on its
      // own lane it cannot: the next event for every other provider is already on its way.
      logger.warning(
        "A notification provider failed",
        metadata: [
          "provider": .string(provider.providerID),
          "event": .string(event.name.rawValue),
          "error": .string(String(describing: error)),
        ])
    }
  }
}
