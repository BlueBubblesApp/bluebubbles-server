//  WebhookDelivery
//  Whether an endpoint is actually receiving anything, and a way to find out on purpose.
//
//  `WebhookCourier` raises an alert on the tenth consecutive failure, and pauses the
//  webhook from then on (`WebhookBreaker`), both counted here. On its own
//  that leaves the one question anyone has about a webhook (is it working?) answerable
//  only by waiting for ten events to fail, and the commonest failure of all is a URL with a
//  typo in it that never fires and never says so. A registered endpoint that is silently
//  dead looks exactly like a quiet one.
//
//  Two pieces, and they share a code path deliberately:
//
//    - `WebhookDeliveryTracker` holds the last outcome per target, so a list can show it.
//    - `WebhookDelivery.send` is the encode-and-POST, used by real dispatch AND by the test
//      send. A "test" that exercised its own path would prove that the test works.
//
//  The tracked state carries the URL it was recorded for. Row ids are reused by SQLite after
//  a delete, and a stale outcome shown against a newly registered endpoint would be a
//  confident lie rather than a missing answer.
//
//  See `docs/EVENTS.md` and `docs/agents/architecture.md`.

import BBCore
import BBHTTPClient
import BBSerialization
import Foundation
import Logging

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

// MARK: - State

package struct WebhookDeliveryState: Sendable, Equatable {

  package enum Outcome: Sendable, Equatable {
    case delivered
    /// A short human reason: "HTTP 404", "Could not connect to the server". Never the
    /// raw error dump, which is unreadable in a list row.
    case failed(String)

    package var isFailure: Bool {
      if case .failed = self { return true }
      return false
    }
  }

  package let outcome: Outcome
  package let at: Date
  /// Zero after a success. The same counter the alert threshold uses, so what the row shows
  /// and what the alert fires on can never disagree.
  package let consecutiveFailures: Int
  /// The event that was being delivered. "Failed on new-message" is a more useful sentence
  /// than "failed".
  package let event: String
  /// What this outcome was recorded against; see the file comment on reused row ids.
  package let url: String

  package init(
    outcome: Outcome, at: Date, consecutiveFailures: Int, event: String, url: String
  ) {
    self.outcome = outcome
    self.at = at
    self.consecutiveFailures = consecutiveFailures
    self.event = event
    self.url = url
  }

  /// A short reason for a delivery error.
  ///
  /// Deliberately narrow: a status code, a connection problem, or a fallback. Anything
  /// longer does not fit where this is shown, and the full error is already in the log.
  package static func reason(for error: any Error) -> String {
    if let signing = error as? WebhookSigningUnavailable {
      return signing.reason
    }
    if let post = error as? WebhookPostError {
      switch post {
      case .httpStatus(let code): return "HTTP \(code)"
      case .invalidURL: return "Not a valid URL"
      }
    }
    return DiagnosticText.sentence(for: error)
  }
}

/// Last-known delivery state per webhook. In memory only: it describes what this process has
/// observed since it started, which is the honest scope: persisting it would mean showing
/// "delivered" for an endpoint that was last reached before a reboot three weeks ago.
package actor WebhookDeliveryTracker {

  private var states: [Int64: WebhookDeliveryState] = [:]
  /// The newest table only: every element is the whole table.
  private let observers = Broadcaster<[Int64: WebhookDeliveryState]>(.latest)

  package init() {}

  // MARK: Observation

  /// Every change to the table, as the whole table, for a page that shows it.
  ///
  /// The whole map rather than the one row that moved, so a follower holds exactly what
  /// `all()` would return and never has to merge. The page that showed this polled it on a
  /// ten-second sleep (the one timer the app had) because there was nothing to follow.
  /// Same shape as `ToolManager.stream()`.
  package func changes() -> AsyncStream<[Int64: WebhookDeliveryState]> {
    observers.stream()
  }

  private func publish() {
    observers.send(states)
  }

  /// Records an attempt and returns the consecutive failure count after it.
  ///
  /// The count lives here rather than in the sink so that every path that delivers (real
  /// dispatch and the test send) moves the same counter. A successful test send clearing
  /// the failure streak is correct: the endpoint just answered.
  @discardableResult
  package func record(
    id: Int64,
    url: String,
    event: String,
    outcome: WebhookDeliveryState.Outcome,
    at: Date = Date()
  ) -> Int {
    let previous = states[id]
    // A previous outcome recorded against a different URL belongs to a webhook that no
    // longer exists at this id, so its failure streak does not carry over.
    let carried = previous?.url == url ? (previous?.consecutiveFailures ?? 0) : 0
    let failures = outcome.isFailure ? carried + 1 : 0

    states[id] = WebhookDeliveryState(
      outcome: outcome, at: at, consecutiveFailures: failures, event: event, url: url
    )
    publish()
    return failures
  }

  package func state(for id: Int64) -> WebhookDeliveryState? { states[id] }

  package func all() -> [Int64: WebhookDeliveryState] { states }

  package func forget(_ id: Int64) {
    guard states.removeValue(forKey: id) != nil else { return }
    publish()
  }

  /// Drops tracked delivery state for every webhook id not in `ids`, publishing once if any
  /// entry was removed.
  package func retainOnly(_ ids: Set<Int64>) {
    let removed = states.keys.filter { !ids.contains($0) }
    guard !removed.isEmpty else { return }
    for id in removed { states[id] = nil }
    publish()
  }
}

// MARK: - Sending

package enum WebhookDelivery {

  /// Encodes one event for one target and POSTs it.
  ///
  /// Shared by `WebhookSink` and the test send. The subscription is NOT consulted here:
  /// the caller decides who gets this event, which is what lets a test send reach an
  /// endpoint that is subscribed to something narrow without pretending it is subscribed to
  /// the test.
  package static func send(
    _ event: ServerEvent,
    to target: WebhookTarget,
    negotiator: CodecNegotiator,
    transport: any HTTPTransport,
    projection: PayloadProjection = .notification
  ) async throws {
    let capabilities = TargetCapabilities(supportedCodecs: target.codecs)
    let codec = negotiator.resolve(for: capabilities)
    let encoded = try await codec.encode(
      event, projection: projection, capabilities: capabilities
    )
    // The frozen body shape: `{"type": "<event-name>", "data": <payload>}`.
    let body = try JSONValue.object([
      "type": .string(event.name.rawValue),
      "data": encoded.body,
    ]).serialize()

    try await transport.post(
      url: target.url, body: body, headers: try headers(signing: target.signing, body: body),
      followRedirects: target.followRedirects
    )
  }

  /// The request headers for one delivery: JSON, plus the signature when the target has a
  /// secret. Signed over `body` itself, the exact bytes `post` sends.
  ///
  /// A configured secret that could not be read throws rather than posting unsigned; see
  /// `WebhookSigning.unavailable`.
  static func headers(
    signing: WebhookSigning, body: Data, at date: Date = Date()
  ) throws -> [String: String] {
    var headers = ["Content-Type": "application/json"]
    switch signing {
    case .unsigned:
      break
    case .secret(let secret):
      headers.merge(
        WebhookSignature.headers(secret: secret, body: body, timestamp: date)
      ) { _, signed in signed }
    case .unavailable(let reason):
      throw WebhookSigningUnavailable(reason: reason)
    }
    return headers
  }

  /// The event a test send delivers.
  ///
  /// `hello-world` because nothing else in the server ever emits it: it is in the
  /// subscribable vocabulary and has no producer, so a consumer that receives one knows
  /// with certainty that a person pressed a button, rather than having to tell a synthetic
  /// `new-message` apart from a real one.
  package static func testEvent(at date: Date = Date()) -> ServerEvent {
    ServerEvent(
      name: .helloWorld,
      fullPayload: .object([
        "test": .bool(true),
        "message": .string("This is a test event from the BlueBubbles server."),
        "sentAt": .int64(date.epochMilliseconds),
      ]),
      occurredAt: date
    )
  }
}
