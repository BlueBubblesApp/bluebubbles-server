//  ServerEvent
//  The client-facing event vocabulary.
//
//  Every case here exists because a client consumes it, so the names are frozen: they are
//  the socket channel name, the FCM `type` field, and the webhook `type` field all at once.
//  A rename is a client break, not a refactor.
//
//  Note the two that look like typos and are not:
//    - `updated-message`, not `message-updated`. Inconsistent with its siblings; shipped.
//    - `imessage-aliases-removed` (plural) is the event name, while the webhook picker
//      offers `imessage-alias-removed` (singular). Both spellings exist in the codebase and
//      both are reproduced, because a webhook subscribed through the UI holds the singular
//      string and would otherwise match nothing.
//
//  Pacing is a property of the event, not of whoever happens to be emitting it.
//
//  See `docs/EVENTS.md`.

import BBCore
import BBSerialization
import Foundation

package struct EventName: Hashable, Sendable, RawRepresentable, CustomStringConvertible {
  package let rawValue: String
  package init(rawValue: String) { self.rawValue = rawValue }
  package init(_ rawValue: String) { self.rawValue = rawValue }
  package var description: String { rawValue }
}

extension EventName {
  package static let newMessage = EventName("new-message")
  /// Not "message-updated". The inconsistency is shipped.
  package static let updatedMessage = EventName("updated-message")
  package static let messageSendError = EventName("message-send-error")
  package static let groupNameChange = EventName("group-name-change")
  package static let groupIconChanged = EventName("group-icon-changed")
  package static let groupIconRemoved = EventName("group-icon-removed")
  package static let participantRemoved = EventName("participant-removed")
  package static let participantAdded = EventName("participant-added")
  package static let participantLeft = EventName("participant-left")
  package static let chatReadStatusChanged = EventName("chat-read-status-changed")
  package static let typingIndicator = EventName("typing-indicator")
  package static let helloWorld = EventName("hello-world")
  package static let newServer = EventName("new-server")
  package static let serverUpdate = EventName("server-update")
  package static let serverUpdateDownloading = EventName("server-update-downloading")
  package static let serverUpdateInstalling = EventName("server-update-installing")
  package static let incomingFaceTime = EventName("incoming-facetime")
  package static let faceTimeCallStatusChanged = EventName("ft-call-status-changed")
  package static let newFindMyLocation = EventName("new-findmy-location")
  package static let iMessageAliasesRemoved = EventName("imessage-aliases-removed")

  package static let scheduledMessageError = EventName("scheduled-message-error")
  package static let scheduledMessageSent = EventName("scheduled-message-sent")
  package static let scheduledMessageDeleted = EventName("scheduled-message-deleted")
  package static let scheduledMessageUpdated = EventName("scheduled-message-updated")
  package static let scheduledMessageCreated = EventName("scheduled-message-created")

  package static let settingsBackupCreated = EventName("settings-backup-created")
  package static let settingsBackupDeleted = EventName("settings-backup-deleted")
  package static let settingsBackupUpdated = EventName("settings-backup-updated")
  package static let themeBackupCreated = EventName("theme-backup-created")
  package static let themeBackupDeleted = EventName("theme-backup-deleted")
  package static let themeBackupUpdated = EventName("theme-backup-updated")

  /// What the webhook settings UI offers, which is not identical to the set above:
  /// `imessage-alias-removed` here is singular, while the event emitted is plural. A
  /// webhook subscribed through the UI carries the singular string, so matching has to
  /// accept both.
  package static let webhookSubscribable: [EventName] = [
    .newMessage, .updatedMessage, .messageSendError, .groupNameChange,
    .groupIconChanged, .groupIconRemoved, .participantRemoved, .participantAdded,
    .participantLeft, .chatReadStatusChanged, .typingIndicator,
    .scheduledMessageError, .serverUpdate, .newServer, .newFindMyLocation,
    .helloWorld, .incomingFaceTime, .faceTimeCallStatusChanged,
    EventName("imessage-alias-removed"),
    .themeBackupCreated, .themeBackupUpdated, .themeBackupDeleted,
    .settingsBackupCreated, .settingsBackupUpdated, .settingsBackupDeleted,
  ]

  /// The singular spelling the UI offers for the plural event we emit.
  package var webhookAliases: Set<String> {
    if self == .iMessageAliasesRemoved { return [rawValue, "imessage-alias-removed"] }
    return [rawValue]
  }
}

// MARK: - The event

/// An event plus its already-projected payloads.
///
/// The two projections are computed once at construction, not per sink. Serializing at each
/// fan-out site, once for the socket and once for FCM and webhooks, is duplicated work and a
/// duplicated chance to pass the notification flag backwards.
package struct ServerEvent: Sendable {
  package let name: EventName
  /// What the socket receives: the full object.
  package let fullPayload: JSONValue
  /// What FCM and webhooks receive: ~18 fields lighter, size-capped for the 4KB FCM limit.
  /// Identical to `fullPayload` for events that carry no message.
  package let notificationPayload: JSONValue
  package let priority: EventPriority
  package let occurredAt: Date

  package init(
    name: EventName,
    fullPayload: JSONValue,
    notificationPayload: JSONValue? = nil,
    priority: EventPriority = .normal,
    occurredAt: Date = Date()
  ) {
    self.name = name
    self.fullPayload = fullPayload
    self.notificationPayload = notificationPayload ?? fullPayload
    self.priority = priority
    self.occurredAt = occurredAt
  }

  /// The payload a given sink should send.
  package func payload(for projection: PayloadProjection) -> JSONValue {
    switch projection {
    case .full: fullPayload
    case .notification: notificationPayload
    }
  }
}

extension ServerEvent {
  /// `chat-read-status-changed`, in the one shape both of its emitters share.
  ///
  /// The reference sends `{ chatGuid, read }`, the same object to the socket, FCM and webhooks,
  /// at `emitMessage`'s default `"normal"` priority: `read: true` when its poller sees
  /// `last_read_message_timestamp` move and `read: false` from mark-unread. Here the first is
  /// change detection and the second is `ChatInterface.markUnread`.
  ///
  /// `lastReadMessageTimestamp` is ours, declared in `acceptedDifferences`: the column that
  /// moved, in epoch milliseconds, under the key every chat object already carries it as, so a
  /// client reads it the same way from a push as from a sync. Always present, so a client can
  /// rely on the key: null on `read: false`, because going unread leaves the column where it
  /// was and there is no read time to report.
  package static func chatReadStatusChanged(
    chatGUID: String, read: Bool, lastRead: AppleTimestamp?
  ) -> ServerEvent {
    let payload = JSONValue.object([
      "chatGuid": .string(chatGUID),
      "read": .bool(read),
      "lastReadMessageTimestamp": lastRead?.epochMilliseconds.map(JSONValue.int64) ?? .null,
    ])
    return ServerEvent(
      name: .chatReadStatusChanged, fullPayload: payload, notificationPayload: payload,
      priority: .normal)
  }
}

package enum EventPriority: String, Sendable {
  case normal
  case high
}

package enum PayloadProjection: Sendable {
  case full
  case notification
}

// MARK: - Pacing

/// How often an event may be delivered, declared on the event rather than at the call site.
///
/// The only per-event delivery rule the bus applies. **Suppression is not here.** The
/// reference's two push suppressions (`typing-indicator` and `new-findmy-location` are kept
/// off Firebase) are a rule about FIREBASE, not about notifications in general: the reference
/// delivers both to webhooks, and ntfy, a webhook under v1, receives them. So they live in
/// `FirebaseProvider.referenceSubscription`, next to the transport they describe, and any
/// other sink declines what it does not want in its own `accepts`. Webhooks decline nothing
/// they are subscribed to.
package enum EventPacing {

  /// Minimum gap between deliveries of `name`, per rate-limit key: per chat or per device, so
  /// a busy one cannot starve a quiet one, and a burst across many is never coalesced into
  /// one. Nil for an event that is not paced, which is almost all of them.
  package static func minimumInterval(for name: EventName) -> Duration? {
    switch name {
    case .newFindMyLocation:
      // The 250ms gap is the reference's pacing between the items of a batch, expressed here
      // as policy instead of a sleep in the emit loop: the sleep blocks the whole handler, so
      // a 40-device batch stalls FindMy processing for ten seconds.
      //
      // Keyed per DEVICE, by the event's `handle`. The reference paces a batch and emits
      // every item that updated its cache, which is keyed by `handle`; a limit shared by
      // every device coalesced a burst of N into two, and each device left out kept its
      // stale position on every client. Per device, a device updating faster than the gap
      // still coalesces to its newest position. The limit is on delivery to clients: nothing
      // here reaches Apple.
      .milliseconds(250)

    default:
      nil
    }
  }
}

// MARK: - Replay

/// Whether a reconnecting socket client is handed an event it missed, declared on the event
/// rather than in the socket layer, like `EventPacing`.
///
/// A client that asks to replay from a sequence (`since=` on the socket handshake) is given
/// the events it missed that it has no other way to learn, and only those. Everything else is
/// left out of the history altogether, so it costs the ring none of its bounded space.
///
/// **An event not named here is replayed.** That is the safe direction for an event added
/// later and forgotten: replayed when it need not be, a client applies an idempotent update
/// twice; left out when it should not be, a client that asked for its history is silently
/// given an incomplete one.
package enum EventReplay: Sendable, Equatable {

  /// Kept in the history and handed to a client that asks.
  case replayed

  /// A row the client's incremental sync fetches anyway: new rows by `ROWID`, then the rows
  /// whose delivered, read, edited or retracted dates moved (`/message/query`). Replaying it
  /// would send the largest events twice, on the burst a reconnect already is.
  case coveredByIncrementalSync

  /// True only when it happens: a typing indicator, a ringing call, a download's progress.
  /// Handed over late, it is wrong rather than merely old.
  case ephemeral

  package static func policy(for name: EventName) -> EventReplay {
    switch name {
    case .newMessage, .updatedMessage,
      .groupNameChange, .groupIconChanged, .groupIconRemoved,
      .participantAdded, .participantRemoved, .participantLeft:
      // The six group events are rows too (`item_type` 1 to 3), so the ROWID pass brings
      // them back. `message-send-error` is NOT here: a failure on a row the client already
      // has moves none of the dates the sync asks about.
      .coveredByIncrementalSync

    case .typingIndicator, .incomingFaceTime, .faceTimeCallStatusChanged,
      .newFindMyLocation, .helloWorld, .serverUpdateDownloading, .serverUpdateInstalling:
      // FindMy is here for its volume as well: one load pushes every friend, which would
      // evict everything else from the ring, and a client asks for fresh locations anyway.
      .ephemeral

    default:
      .replayed
    }
  }
}
