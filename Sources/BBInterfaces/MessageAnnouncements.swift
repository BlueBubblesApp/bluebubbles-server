//  MessageAnnouncements
//  How a message becomes the event a client is sent: its name, its priority, and the two
//  payloads, decided in one place.
//
//  The socket, push and webhook payloads of a message event are a frozen client contract,
//  and two callers announce messages: the chat.db watcher (`ChangeDetectionService`), for
//  every row it sees arrive or change, and the send path (`SentMessages.announceMatch`), for
//  the row a send produced. A caller choosing its own serializer configurations leaves a
//  projection corrected for one kind of event wrong for the same kind coming from the other
//  caller, so both name a `Kind` and this type answers the rest.
//  `MessageAnnouncementPinTests` holds every kind's payloads to recorded bytes.
//
//  What stays with each caller is what only it knows: which kind a row is (the watcher reads
//  the changed fields and the group-change columns; a send knows whether its row failed),
//  and how the context was loaded. `loadsParticipants` says whether it must carry the roster.

import BBCore
import BBEvents
import BBIMessage
import BBIMessageModel
import BBSerialization

/// The event a message is announced as, and the payloads it carries.
package enum MessageAnnouncements {

  /// What a message is being announced as.
  package enum Kind: Sendable, Equatable {
    /// A row the watcher saw arrive.
    case newMessage
    /// A row the watcher saw change.
    case updatedMessage
    /// A row the watcher saw record a failure.
    case sendError
    /// The row a send carrying `tempGuid` produced: `new-message`, or `message-send-error`
    /// when the row records a failure. See `SentMessages.announceMatch`.
    case sendMatch(failed: Bool)
    /// A group change, as one of the six group events. The row's own `new-message` is a
    /// second announcement, of kind `newMessage`.
    case groupChange(EventName)

    package var eventName: EventName {
      switch self {
      case .newMessage: .newMessage
      case .updatedMessage: .updatedMessage
      case .sendError: .messageSendError
      case .sendMatch(let failed): failed ? .messageSendError : .newMessage
      case .groupChange(let name): name
      }
    }

    /// What the socket is sent.
    ///
    /// A group event carries the chats WITH their participants and none of the parsed
    /// blobs (`.groupEvent`); every other kind is the whole message (`.full`).
    var fullConfig: MessageSerializerConfig {
      switch self {
      case .groupChange: .groupEvent
      default: .full
      }
    }

    /// What push and webhooks are sent. The reference uses a different shape per kind:
    ///
    ///   new-message        participants on, chats on (`.notification`)
    ///   updated-message    participants off, chats off (`.notificationUpdate`)
    ///   send error, match  participants off, chats on (`.notificationSendError`)
    ///   group rename       participants off, chats on (`.notificationGroupRename`)
    ///   other group event  `.notification`
    ///
    /// Sending `.notification` to all of them pushed a chat object and its whole roster on
    /// every edit, unsend, reaction and read receipt, which `FCMSender` then had to shed
    /// against Google's 4 KB cap.
    var notificationConfig: MessageSerializerConfig {
      switch self {
      case .newMessage: .notification
      case .updatedMessage: .notificationUpdate
      case .sendError, .sendMatch: .notificationSendError
      case .groupChange(let name):
        name == .groupNameChange ? .notificationGroupRename : .notification
      }
    }

    /// Whether the socket payload gains `appPayload` on an iMessage-app balloon. Every
    /// message kind does; a group event, whose row is never a balloon and whose socket shape
    /// parses no blobs, does not. The notification payload never does: see
    /// `MessageReader.withAppPayload`.
    var decodesAppPayload: Bool {
      if case .groupChange = self { return false }
      return true
    }

    /// Whether the serializer context must carry the chats' participants, for either
    /// payload. A caller that loads them only when this says so runs no roster query for
    /// an update, which is most of the traffic on a busy chat.
    package var loadsParticipants: Bool {
      fullConfig.loadChatParticipants || notificationConfig.loadChatParticipants
    }
  }

  /// The socket payload and the notification payload for `row`.
  ///
  /// `echoing` is merged into both after serializing: a client's correlation token
  /// (`tempGuid`), or a deleted message's `dateDeleted`. Neither is a column, and each is
  /// absent unless there is one.
  package static func payloads(
    _ kind: Kind, row: IMessageRow, context: MessageSerializer.Context,
    serializer: MessageSerializer, echoing echoed: [String: JSONValue] = [:]
  ) -> (full: JSONValue, notification: JSONValue) {
    var full = serializer.serialize(row, context: context, config: kind.fullConfig)
    if kind.decodesAppPayload {
      full = MessageReader.withAppPayload(full, row: row)
    }
    let notification = serializer.serialize(
      row, context: context, config: kind.notificationConfig, audience: .notification)
    guard !echoed.isEmpty else { return (full, notification) }
    return (full.merging(echoed), notification.merging(echoed))
  }

  /// FCM priority, and it is not cosmetic: Android defers a `normal`-priority data message
  /// under Doze and App Standby, so an incoming iMessage can arrive minutes late on a phone
  /// that has been idle.
  ///
  /// High is exactly one case, as the reference has it: a new message somebody else sent.
  /// A message the account sent itself has already been seen on the device that sent it,
  /// and every other kind (an update, a send error, a send's match, the six group events)
  /// is normal.
  package static func priority(_ kind: Kind, row: IMessageRow) -> EventPriority {
    kind == .newMessage && !row.isFromMe ? .high : .normal
  }

  /// The event `row` is announced as: its name, both payloads and its priority.
  package static func event(
    _ kind: Kind, row: IMessageRow, context: MessageSerializer.Context,
    serializer: MessageSerializer, echoing echoed: [String: JSONValue] = [:]
  ) -> ServerEvent {
    let (full, notification) = payloads(
      kind, row: row, context: context, serializer: serializer, echoing: echoed)
    return ServerEvent(
      name: kind.eventName, fullPayload: full, notificationPayload: notification,
      priority: priority(kind, row: row))
  }
}
