//  WebhookSink / NtfySink
//  Outbound HTTP delivery, written against the public `EventSink` protocol.
//
//  Both are deliberately implemented through the public extension surface rather than being
//  special-cased inside the bus. That is the standing proof the seam is expressive enough:
//  if a built-in needs a private hook, the extension API is not good enough yet.
//
//  The body shape is fixed by the contract: `{"type": "<event-name>", "data": <payload>}`,
//  posted as JSON. Consumers parse it, so it does not change.
//
//  See `docs/EVENTS.md`.

import BBCore
import BBDiagnostics
import BBHTTPClient
import BBSerialization
import Foundation
import Logging

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

// MARK: - Webhook

package struct WebhookTarget: Sendable, Identifiable {
  package let id: Int64
  package let url: String
  /// Event names, or `["*"]` for everything.
  package let events: [String]
  /// Per-target, and separate from the server preference on purpose: a self-hosted
  /// consumer on the same LAN has entirely different trust properties from Google's push
  /// infrastructure, so it can stay on legacy-v1 while FCM moves to sealed-v2.
  package let codecs: Set<CodecIdentifier>
  /// Whether delivery may follow a 3xx.
  ///
  /// Per-target and off for a new webhook, because the URL is the whole of what an operator
  /// approved: a redirect followed would let a 3xx from an approved endpoint re-point the
  /// POST, message content included, at anything this server can reach,
  /// loopback included. Some endpoints legitimately redirect (a load balancer, a moved path),
  /// so it is a switch rather than a prohibition. See `InterfacesSchema`'s migration for why
  /// webhooks that predate the column are `true`.
  package let followRedirects: Bool
  /// Whether each POST carries an HMAC signature, and with what. Resolved from the Keychain
  /// before the target reaches a sink; see `WebhookSignature` and `WebhookSigningKeyring`.
  package let signing: WebhookSigning

  package init(
    id: Int64, url: String, events: [String], codecs: Set<CodecIdentifier> = [.legacyV1],
    followRedirects: Bool = false, signing: WebhookSigning = .unsigned
  ) {
    self.id = id
    self.url = url
    self.events = events
    self.codecs = codecs
    self.followRedirects = followRedirects
    self.signing = signing
  }

  func matches(_ name: EventName) -> Bool {
    if events.contains("*") { return true }
    // Checked against the alias set, since the settings UI offers
    // `imessage-alias-removed` (singular) for an event emitted as
    // `imessage-aliases-removed` (plural). Matching only the exact name would make that
    // subscription silently dead.
    return !name.webhookAliases.isDisjoint(with: Set(events))
  }
}

/// Every configured webhook, each on its own lane.
///
/// One sink to the bus, many destinations behind it, and the destinations are independent:
/// `deliver` queues the event on each matching webhook's `DeliveryLane` and returns. A sink
/// that waited for every webhook per event put them all on the bus's one lane, so a URL that
/// never answered cost every other webhook its timeout on every event, and once the bus lane
/// filled, the healthy ones lost events too. Per webhook, order is kept, the queue is bounded
/// (dropping the oldest, counted and logged), and what one endpoint does reaches no other.
///
/// There is no cap on how many webhooks post at once: one request per webhook at a time is
/// already the bound, and a shared cap would put the endpoints back behind each other.
///
/// A webhook that keeps failing is paused rather than tried on every event; see
/// `WebhookBreaker`. The attempt itself, the pause and the alert are `WebhookCourier`'s.
package actor WebhookSink: EventSink {

  package nonisolated let id = SinkID.webhook

  private let targets: @Sendable () async -> [WebhookTarget]
  private let courier: WebhookCourier
  /// One per webhook, by row id. Created on its first event, canceled when the row goes.
  private var lanes: [Int64: DeliveryLane<WebhookCourier.Delivery>] = [:]

  /// - Parameters:
  ///   - deliveries: Consecutive failures per target, and the last outcome for each: held in
  ///     the tracker rather than here, so the settings list can show what this sink knows,
  ///     and so the breaker and the row read the same count.
  ///   - clock: What the breaker measures a pause against. A test moves it by hand.
  ///   - attemptTimeout: The longest one POST may take, whatever the transport does. The
  ///     bus's per-event timeout bounds `deliver`, which now only queues, so this is what
  ///     stops a transport that never returns from holding its lane for ever.
  package init(
    targets: @escaping @Sendable () async -> [WebhookTarget],
    negotiator: CodecNegotiator = .legacyOnly(),
    transport: any HTTPTransport,
    logger: Logger = Logger(label: "bluebubbles.webhooks"),
    alerts: (any AlertRaising)? = nil,
    deliveries: WebhookDeliveryTracker = WebhookDeliveryTracker(),
    breaker: WebhookBreaker = .standard,
    clock: any BBClock = SystemClock(),
    attemptTimeout: Duration = .seconds(30)
  ) {
    self.targets = targets
    self.courier = WebhookCourier(
      negotiator: negotiator, transport: transport, logger: logger, alerts: alerts,
      deliveries: deliveries, breaker: breaker, clock: clock, attemptTimeout: attemptTimeout
    )
  }

  /// Finished, not canceled: an event accepted before the sink was released is still
  /// delivered. Each lane holds the courier, never this actor, so it can.
  deinit {
    for lane in lanes.values { lane.finish() }
  }

  package func accepts(_ event: ServerEvent) async -> Bool {
    await targets().contains { $0.matches(event.name) }
  }

  package func deliver(_ event: ServerEvent) async throws {
    let current = await targets()
    await retireLanes(keeping: Set(current.map(\.id)))
    for target in current where target.matches(event.name) {
      // The target travels with the event, so an edit to a webhook's URL, codecs or secret
      // applies from the next event on, in order, on the same lane.
      let delivery = WebhookCourier.Delivery(event: event, target: target)
      if lane(for: target.id).enqueue(delivery) == .queuedDroppingOldest {
        courier.noteDrop(for: target)
      }
    }
  }

  /// Cancels lanes and drops tracker state for webhooks no longer present in `ids`.
  ///
  /// Called on webhook table changes so deleting a webhook stops its queued backlog at once
  /// rather than waiting for the next unrelated event to reach `deliver(_:)`.
  package func reconcileTargets(keeping ids: Set<Int64>) async {
    await retireLanes(keeping: ids)
  }

  package func settle() async {
    for lane in Array(lanes.values) { await lane.settle() }
  }

  package var backlog: Int {
    get async { lanes.values.reduce(0) { $0 + $1.backlog } }
  }

  private func lane(for id: Int64) -> DeliveryLane<WebhookCourier.Delivery> {
    if let lane = lanes[id] { return lane }
    let created = DeliveryLane<WebhookCourier.Delivery>(capacity: EventBus.laneCapacity) {
      [courier] delivery in
      await courier.attempt(delivery)
    }
    lanes[id] = created
    return created
  }

  /// A webhook that has been deleted gets nothing more, including what was queued for it.
  private func retireLanes(keeping ids: Set<Int64>) async {
    for (id, lane) in lanes where !ids.contains(id) {
      lane.cancel()
      lanes[id] = nil
    }
    await courier.pruneDeleted(keeping: ids)
  }
}

// MARK: - ntfy

/// A first-class ntfy sink.
///
/// Users do this through generic webhooks today, which means hand-building topic URLs and
/// getting no title, priority, or click action, so every notification arrives as a wall of
/// JSON. A real sink maps the event onto ntfy's actual header protocol.
package struct NtfyTarget: Sendable {
  package let serverURL: String
  package let topic: String
  package let accessToken: String?
  package let events: [String]

  package init(
    serverURL: String = "https://ntfy.sh",
    topic: String,
    accessToken: String? = nil,
    events: [String] = ["*"]
  ) {
    self.serverURL = serverURL
    self.topic = topic
    self.accessToken = accessToken
    self.events = events
  }

  var endpoint: String {
    serverURL.hasSuffix("/") ? "\(serverURL)\(topic)" : "\(serverURL)/\(topic)"
  }

  func matches(_ name: EventName) -> Bool {
    events.contains("*") || !name.webhookAliases.isDisjoint(with: Set(events))
  }
}

/// ntfy as a notification transport, not as a webhook.
///
/// ntfy is a Firebase REPLACEMENT: someone configuring it is leaving Google, not
/// subscribing a URL, so it routes with push and does not receive typing indicators and
/// FindMy bursts, which are exactly the two the reference keeps off push.
///
/// Its size limit, if the operator set one, is its own: ntfy's `message-size-limit` is
/// configurable and its docs warn that anything over 4 KB is "not recommended, and largely
/// untested". That is a different number from Firebase's and belongs here, not above.
package struct NtfyProvider: NotificationProvider {

  /// Static as well as a member; see `FirebaseProvider.providerID` for why.
  package static let identifier = "ntfy"
  package var providerID: String { Self.identifier }
  package var subscription: EventSubscription {
    // The topic's own event list, which the settings UI already exposes and which ships as
    // `*`. `.all` when it is, so the routing policy alone decides.
    target.events.contains("*")
      ? .all
      : .only(Set(EventName.webhookSubscribable.filter { target.matches($0) }))
  }

  private let target: NtfyTarget
  private let transport: any HTTPTransport
  private let logger: Logger

  package init(
    target: NtfyTarget,
    transport: any HTTPTransport,
    logger: Logger = Logger(label: "bluebubbles.ntfy")
  ) {
    self.target = target
    self.transport = transport
    self.logger = logger
  }

  /// A configured topic is always ready: ntfy needs no registration handshake and no token
  /// list, so there is nothing that can be absent the way FCM's devices can.
  package var isReady: Bool { get async { !target.topic.isEmpty } }

  package func send(_ event: ServerEvent) async throws {
    var headers = ["Content-Type": "text/plain; charset=utf-8"]
    headers["Title"] = Self.title(for: event)
    headers["Priority"] = event.priority == .high ? "high" : "default"
    headers["Tags"] = Self.tags(for: event)
    if let token = target.accessToken {
      headers["Authorization"] = "Bearer \(token)"
    }

    let started = ContinuousClock.now
    try await transport.post(
      url: target.endpoint,
      body: Data(Self.body(for: event).utf8),
      headers: headers,
      // `true`, unlike a webhook's default, and it is a different situation rather than an
      // inconsistency. An ntfy endpoint is typed into the settings window by the operator and
      // is a public relay by design (ntfy.sh redirects), so there is no per-endpoint switch to
      // hang this on and nothing about following one that the operator did not already choose
      // by naming that host. Webhooks are registrable over the API by anything holding the
      // password, which is the reason the default differs there.
      followRedirects: true
    )
    // No topic and no body: the topic is what lets anyone read the feed, and the body is
    // the message text.
    logger.debug(
      "ntfy notification sent",
      metadata: [
        "event": .string(event.name.rawValue),
        "ms": .stringConvertible((ContinuousClock.now - started).milliseconds),
      ])
  }

  /// A human title. The whole reason this is not a generic webhook.
  static func title(for event: ServerEvent) -> String {
    switch event.name {
    case .newMessage: "New message"
    case .updatedMessage: "Message updated"
    case .messageSendError: "Message failed to send"
    case .groupNameChange: "Group renamed"
    case .participantAdded: "Participant added"
    case .participantRemoved: "Participant removed"
    case .participantLeft: "Participant left"
    case .incomingFaceTime: "Incoming FaceTime call"
    case .serverUpdate: "Server update available"
    case .newServer: "Server address changed"
    case .scheduledMessageError: "Scheduled message failed"
    default: event.name.rawValue.replacingOccurrences(of: "-", with: " ").capitalized
    }
  }

  static func tags(for event: ServerEvent) -> String {
    switch event.name {
    case .newMessage: "speech_balloon"
    case .messageSendError, .scheduledMessageError: "warning"
    case .incomingFaceTime: "telephone"
    case .serverUpdate: "arrow_up"
    default: "bell"
    }
  }

  /// The message text, or a fixed sentence when the event has none.
  ///
  /// NEVER the payload. A topic on a public relay is readable by anyone who knows its name,
  /// and the payload of an event with no text carries handles, chat GUIDs and participant
  /// addresses: falling back to it published exactly what the text is withheld for. The
  /// title header already says what happened; the body only has to be non-empty.
  static func body(for event: ServerEvent) -> String {
    // Through the serializer's own key, so a rename there cannot blank every ntfy body.
    if let text = event.notificationPayload[MessageWireKey.text]?.stringValue, !text.isEmpty {
      return text
    }
    return genericBody
  }

  /// The body of an event that has no message text.
  static let genericBody = "Open BlueBubbles for details."
}

// MARK: - Transport

extension HTTPTransport {
  /// One POST to a webhook or an ntfy topic, refused unless the answer is a 2xx.
  ///
  /// - Parameter followRedirects: whether a 3xx may be followed. A parameter rather than a
  ///   property of the transport, because it is a property of the TARGET: one server
  ///   delivers to every webhook, and each one carries its own answer. Refused, the 3xx comes
  ///   back as the response and is reported as "HTTP 302", which is the honest description
  ///   of what happened and tells an operator exactly which switch to turn on.
  func post(
    url: String, body: Data, headers: [String: String], followRedirects: Bool
  ) async throws {
    guard let target = URL(string: url) else { throw WebhookPostError.invalidURL(url) }
    let response = try await send(
      HTTPRequest(
        method: "POST", url: target, headers: headers, body: body, timeout: .seconds(15),
        redirects: followRedirects ? .followDroppingCredentialsOffHost : .refuse))
    guard response.isSuccess else { throw WebhookPostError.httpStatus(response.status) }
  }
}

/// Why a webhook or an ntfy POST was not delivered, when the endpoint answered.
package enum WebhookPostError: BBError {
  case invalidURL(String)
  case httpStatus(Int)

  package var code: String {
    switch self {
    case .invalidURL: "webhook.invalid_url"
    case .httpStatus: "webhook.http_status"
    }
  }

  package var domain: Subsystem { .webhooks }

  package var title: String { "A webhook could not be delivered" }

  package var body: String {
    switch self {
    case .invalidURL(let url): "\(url) is not a URL this server can post to."
    case .httpStatus(let status): "The endpoint answered \(status)."
    }
  }

  package var context: [String: DiagnosticValue] {
    if case .httpStatus(let status) = self { return ["status": .int(status)] }
    return [:]
  }
}
