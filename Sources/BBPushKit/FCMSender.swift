//  FCMSender
//  Notification delivery over FCM HTTP v1.
//
//  The legacy API had `sendMulticast(tokens:)`; HTTP v1 does not: each token is its own
//  request. That reads like a downgrade and is the opposite:
//
//    - **Dead tokens are pruned immediately.** A per-token `UNREGISTERED` says exactly which
//      device is gone, so it can be removed on the spot. Today a dead token lingers until the
//      31-day `purgeOldDevices` sweep, and every notification in between is wasted work.
//    - **One device's failure stops being everyone's.** A payload rejected for one token no
//      longer obscures the outcome for the rest.
//
//  Requests run concurrently and bounded, because a user with many devices should not wait on
//  a serial loop, and an unbounded fan-out is how a slow network turns into thousands of
//  in-flight requests.
//
//  See `docs/EVENTS.md`.

import BBCore
import Foundation
import Logging

package enum NotificationPriority: String, Sendable, Equatable {
  case normal
  case high
}

/// The outcome for one device.
package enum DeliveryOutcome: Sendable, Equatable {
  case delivered
  /// The token is dead. FCM says so explicitly, so the caller removes it now.
  case tokenExpired
  /// Over FCM's 4KB data limit. Not retryable, and not the token's fault.
  case payloadTooLarge
  case failed(reason: String)
}

package struct DeliveryReport: Sendable, Equatable {
  package let outcomes: [String: DeliveryOutcome]

  package init(outcomes: [String: DeliveryOutcome]) {
    self.outcomes = outcomes
  }

  package var deliveredCount: Int {
    outcomes.values.filter { $0 == .delivered }.count
  }
  package var failureCount: Int { outcomes.count - deliveredCount }
  /// Tokens FCM reported as dead. Pruned by the caller immediately.
  package var expiredTokens: [String] {
    outcomes.filter { $0.value == .tokenExpired }.map(\.key).sorted()
  }
}

package actor FCMSender {

  /// FCM's hard limit on a data payload.
  package static let maximumPayloadBytes = 4096

  /// What Google weighs: the whole `data` map, serialized.
  static func payloadSize(of data: [String: String]) -> Int? {
    (try? JSONSerialization.data(withJSONObject: data))?.count
  }

  /// Sheds the largest droppable field from an oversized payload.
  ///
  /// `chats[].participants` is the concession, and it is the reference's too: it is by far
  /// the biggest optional field, and a notification without it still routes and renders:
  /// the client reads the chat GUID, not the roster, to decide where the message goes.
  ///
  /// Operates on the JSON inside `data["data"]`, which is a STRING: FCM data payloads are
  /// string-to-string maps, so the message rides as encoded JSON. Anything that cannot be
  /// decoded is returned untouched rather than mangled: an oversized payload is better than
  /// a corrupt one, and the caller refuses it a moment later either way.
  static func trimmed(_ data: [String: String]) -> [String: String] {
    guard let encoded = data["data"],
      var object = (try? JSONSerialization.jsonObject(with: Data(encoded.utf8)))
        as? [String: Any],
      var chats = object["chats"] as? [[String: Any]]
    else { return data }

    for index in chats.indices { chats[index].removeValue(forKey: "participants") }
    object["chats"] = chats

    guard let reencoded = try? JSONSerialization.data(withJSONObject: object),
      let string = String(data: reencoded, encoding: .utf8)
    else { return data }

    var trimmed = data
    trimmed["data"] = string
    return trimmed
  }
  /// Concurrency ceiling. High enough that a household's devices go out together, low
  /// enough that a stalled network cannot pile up unboundedly.
  package static let maximumConcurrentSends = 8

  private let api: GoogleAPIClient
  private let projectId: String
  private let logger: Logger
  /// What the waits between retries sleep on. Injected so a test of the retry schedule does
  /// not wait it out; the default is the wall clock.
  private let clock: any Clock<Duration>

  package init(
    api: GoogleAPIClient,
    projectId: String,
    logger: Logger = Logger(label: "bluebubbles.push.fcm"),
    clock: any Clock<Duration> = ContinuousClock()
  ) {
    self.api = api
    self.projectId = projectId
    self.logger = logger
    self.clock = clock
  }

  private var endpoint: String {
    "https://fcm.googleapis.com/v1/projects/\(projectId)/messages:send"
  }

  /// Sends one data payload to many devices.
  ///
  /// - Parameter data: Data-only, as today. A `notification` block would make the OS render
  ///   its own alert, which is not what this app wants: the client builds the notification
  ///   from the payload.
  @discardableResult
  package func send(
    data: [String: String],
    to tokens: [String],
    priority: NotificationPriority = .normal
  ) async throws -> DeliveryReport {
    guard !tokens.isEmpty else { return DeliveryReport(outcomes: [:]) }

    // Checked once rather than per token: the payload is identical for all of them, so
    // failing 30 requests to learn the same fact is pure waste.
    guard let payload = fitted(data, devices: tokens.count) else {
      return DeliveryReport(
        outcomes: Dictionary(uniqueKeysWithValues: tokens.map { ($0, .payloadTooLarge) })
      )
    }

    logger.debug(
      "Sending FCM notification",
      metadata: [
        "devices": .stringConvertible(tokens.count),
        "priority": .string(priority.rawValue),
      ])

    let outcomes = await fanOut(payload, to: tokens, priority: priority)

    let report = DeliveryReport(outcomes: outcomes)
    if report.failureCount > 0 {
      // ABOVE the default level, which is `info`. Both of this file's failure lines were
      // `debug`, so a push that reached nobody left no trace in a default log bundle — and a
      // bundle is the whole of what a user can send when they report that notifications are
      // unreliable. A total failure is a `warning` because it is the signature of a revoked
      // service account or a network that is gone; a partial one stays quieter, since one
      // dead device among many is ordinary.
      let everythingFailed = report.deliveredCount == 0
      let message: Logger.Message = "Some notifications were not delivered"
      let metadata: Logger.Metadata = [
        "delivered": .stringConvertible(report.deliveredCount),
        "failed": .stringConvertible(report.failureCount),
        "expired": .stringConvertible(report.expiredTokens.count),
      ]
      if everythingFailed {
        logger.warning(message, metadata: metadata)
      } else {
        logger.info(message, metadata: metadata)
      }
    }
    return report
  }

  /// The payload as it will be sent: `data`, trimmed when it is over FCM's limit, or nil
  /// when trimming cannot bring it under.
  private func fitted(_ data: [String: String], devices: Int) -> [String: String]? {
    // THIS is where the 4 KB limit lives, and the only place it should. It is Google's
    // number, not a property of an event or of a notification in general: ntfy's is set by
    // whoever runs the server, a UnifiedPush distributor's is invisible from here, and a
    // webhook has none. What Google weighs is the `data` map below (keys, JSON-string
    // escaping and all) so the cap is measured here, on the exact bytes sent, rather than
    // guessed at from the message object in the serializer.
    var shrunk = data
    if let size = Self.payloadSize(of: data), size > Self.maximumPayloadBytes {
      shrunk = Self.trimmed(data)
      let trimmedSize = Self.payloadSize(of: shrunk) ?? size
      logger.warning(
        "Notification payload exceeded FCM's size limit and was trimmed",
        metadata: [
          "bytes": .stringConvertible(size),
          "trimmedTo": .stringConvertible(trimmedSize),
          "limit": .stringConvertible(Self.maximumPayloadBytes),
        ])

      // Still over after shedding what can be shed. Refused rather than sent, because
      // Google refuses it anyway and a per-token round trip to learn that is waste.
      if trimmedSize > Self.maximumPayloadBytes {
        logger.warning(
          "Notification is still over FCM's size limit after trimming; not sent",
          metadata: [
            "bytes": .stringConvertible(trimmedSize),
            "limit": .stringConvertible(Self.maximumPayloadBytes),
            "devices": .stringConvertible(devices),
          ])
        return nil
      }
    }

    return shrunk
  }

  /// Sends `payload` to every token, a bounded number at a time.
  private func fanOut(
    _ payload: [String: String], to tokens: [String], priority: NotificationPriority
  ) async -> [String: DeliveryOutcome] {
    var outcomes: [String: DeliveryOutcome] = [:]
    // A bounded group rather than one task per token.
    await withTaskGroup(of: (String, DeliveryOutcome).self) { group in
      var iterator = tokens.makeIterator()
      var running = 0

      func startNext() {
        guard let token = iterator.next() else { return }
        running += 1
        group.addTask { [self] in
          (token, await deliver(data: payload, to: token, priority: priority))
        }
      }

      for _ in 0..<min(Self.maximumConcurrentSends, tokens.count) { startNext() }
      while let (token, outcome) = await group.next() {
        outcomes[token] = outcome
        running -= 1
        startNext()
      }
    }
    return outcomes
  }

  /// How a transport failure or a 5xx/429 is retried.
  ///
  /// There was no retry at all: one attempt per token, and a `transportFailed` — a network
  /// that was down for forty-five seconds — silently dropped every notification in that
  /// window, for ever, with nothing above `debug` to say so. A notification is worth a few
  /// seconds of persistence; it is not worth minutes, because a message that arrives long
  /// enough after the fact is its own kind of wrong.
  static let retryDelays: [Duration] = [.milliseconds(500), .seconds(2)]

  /// Whether an outcome is worth trying again.
  ///
  /// Deliberately narrow. `tokenExpired` means the device is gone and retrying would delay
  /// the removal that keeps dead tokens out of the database; `payloadTooLarge` will be
  /// exactly as large next time. Only a transport failure or a server-side 5xx/429 can
  /// succeed on a second attempt, and the existing `classify` already keeps the first two
  /// apart from the rest.
  static func isRetryable(_ outcome: DeliveryOutcome, status: UInt?) -> Bool {
    switch outcome {
    case .delivered, .tokenExpired, .payloadTooLarge: return false
    case .failed:
      // No status at all is a transport failure: the request never reached Google.
      guard let status else { return true }
      return status == 429 || (500...599).contains(status)
    }
  }

  private func deliver(
    data: [String: String],
    to token: String,
    priority: NotificationPriority
  ) async -> DeliveryOutcome {
    var last = DeliveryOutcome.failed(reason: "not attempted")
    let settled = try? await clock.retry(.delays(Self.retryDelays)) { _ in
      let attempt = await attemptDelivery(data: data, to: token, priority: priority)
      last = attempt.0
      return attempt
    } until: { outcome, status in
      !Self.isRetryable(outcome, status: status)
    }
    // `try?`: an attempt does not throw, so only a canceled wait reaches here, and then the
    // last outcome stands as the answer.
    return settled?.0 ?? last
  }

  /// One attempt, and the HTTP status behind it where there was one.
  ///
  /// The status is returned alongside rather than folded into the outcome because
  /// `DeliveryOutcome` is what the CALLER acts on and does not need it, while the retry
  /// decision cannot be made without it: a 400 and a 503 are both `.failed`.
  ///
  /// `UInt` because that is what `GoogleAPIError.requestFailed` carries.
  private func attemptDelivery(
    data: [String: String],
    to token: String,
    priority: NotificationPriority
  ) async -> (DeliveryOutcome, UInt?) {
    let message: [String: Any] = [
      "message": [
        "token": token,
        "data": data,
        "android": [
          "priority": priority.rawValue,
          // HTTP v1 takes a duration string in SECONDS. The legacy library took
          // milliseconds: the reference passes `24 * 60 * 60 * 1000` with a
          // comment noting the docs disagree with the library. Here it is "86400s",
          // which is what the v1 API actually documents and accepts.
          "ttl": "86400s",
        ],
      ]
    ]

    do {
      let body = try JSONSerialization.data(withJSONObject: message)
      _ = try await api.send(method: "POST", url: endpoint, body: body)
      return (.delivered, nil)
    } catch let error as GoogleAPIError {
      let outcome = Self.classify(error)
      // Status and code only. The token is the device's identity and never goes in a log.
      var metadata: Logger.Metadata = ["outcome": .string(String(describing: outcome))]
      var status: UInt?
      if case .requestFailed(let code, let reason, _) = error {
        status = code
        metadata["status"] = .stringConvertible(code)
        metadata["code"] = .string(reason ?? "-")
      }
      // Per TOKEN, so it stays at `debug`: one dead device among many is ordinary, and the
      // line that has to survive the default level is the summary above.
      logger.debug("FCM rejected a notification", metadata: metadata)
      return (outcome, status)
    } catch {
      return (.failed(reason: String(describing: error)), nil)
    }
  }

  /// Maps FCM's error codes onto outcomes the caller can act on.
  ///
  /// `code` is FCM's own `errorCode` when the response carries one (see
  /// `GoogleAPIClient.decodeError`). `UNREGISTERED`, and an `INVALID_ARGUMENT` that is about
  /// the token, mean the device is gone; treating them as generic failures is what leaves
  /// dead tokens in the database for a month.
  ///
  /// NOTHING ELSE PRUNES, and in particular not a 404 or a `NOT_FOUND`. Those are also what
  /// FCM answers for a project id it does not know, which is a fault of THIS server and
  /// arrives for every device at once: expiring on them deleted every registered device over
  /// one configuration mistake. `SENDER_ID_MISMATCH` stays a failure for the same reason:
  /// credentials for the wrong project produce it for every token. A dead token that is
  /// missed here is still removed by the 31-day sweep; a live one deleted here is gone.
  static func classify(_ error: GoogleAPIError) -> DeliveryOutcome {
    guard case .requestFailed(_, let code, let message) = error else {
      if case .transportFailed(let reason) = error { return .failed(reason: reason) }
      return .failed(reason: String(describing: error))
    }

    switch code {
    case "UNREGISTERED":
      return .tokenExpired
    case "INVALID_ARGUMENT":
      // Ambiguous: a bad token and a bad payload share this code. The message
      // distinguishes them, and getting it wrong would delete live devices.
      if message.localizedCaseInsensitiveContains("registration token")
        || message.localizedCaseInsensitiveContains("not a valid fcm")
      {
        return .tokenExpired
      }
      return .failed(reason: message)
    default:
      return .failed(reason: message)
    }
  }
}

extension Clock where Duration == Swift.Duration {
  /// `retrying` on this clock.
  ///
  /// A method rather than a call so it can be reached through the `any Clock<Duration>` the
  /// sender stores: calling a method opens the existential, and passing it to `retrying`'s
  /// generic `clock:` does not compile.
  fileprivate func retry<T>(
    _ schedule: RetrySchedule,
    isolation: isolated (any Actor)? = #isolation,
    _ attempt: (_ number: Int) async throws -> T,
    until isDone: (T) -> Bool
  ) async throws -> T {
    try await retrying(schedule, clock: self, isolation: isolation, attempt, until: isDone)
  }
}
