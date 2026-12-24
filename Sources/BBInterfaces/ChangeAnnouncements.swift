//  ChangeAnnouncements
//  What a change the chat.db watcher detected announces: which events, in which order, and
//  the chat each one is filed and rate-limited under.
//
//  Pure builders over a detected change, a serializer and a hydrator, so the rules can be
//  asserted against a fixture database without standing up the watcher or the composition
//  root. `ChangeDetectionService` is the one caller: it runs them for every change in a batch
//  and emits what they return. What a message event carries is `MessageAnnouncements`; this
//  type decides which kind a detected row is, and whether a group change goes out first.

import BBCore
import BBEvents
import BBIMessage
import BBIMessageModel
import BBSerialization
import Foundation

/// The events one detected change announces.
package enum ChangeAnnouncements {

  /// A message event, with the chat it was hydrated with.
  package struct Announcement: Sendable {
    package let event: ServerEvent
    /// The GUID of the chat the payload names first, as chat.db stores it: the chat a
    /// client files the message under.
    ///
    /// Not `cache_roomnames`, which is a GROUP's room name and NULL for every one-to-one
    /// chat. Keyed on that, every one-to-one conversation logged as no chat at all and
    /// shared one rate-limit key, so a policy on message events would have let a busy
    /// conversation starve every other one-to-one chat.
    package let chatGUID: String
  }

  /// Maps a detected change onto the client-facing event vocabulary.
  ///
  /// Returns nil for changes with no client event: not every column that moves is
  /// something a client is told about, and emitting one anyway would be a new event name
  /// no client knows. Also nil for a message with no chat to name: see `EventHydrator.context`.
  package static func event(
    for change: MessageChange,
    serializer: MessageSerializer?,
    hydrator: inout EventHydrator
  ) async -> ServerEvent? {
    await announcement(for: change, serializer: serializer, hydrator: &hydrator)?.event
  }

  /// `event(for:serializer:hydrator:)`, plus the chat the pump logs and rate-limits by.
  package static func announcement(
    for change: MessageChange,
    serializer: MessageSerializer?,
    hydrator: inout EventHydrator
  ) async -> Announcement? {
    guard let serializer else { return nil }

    // NAMED FIRST, because the kind decides the notification shape and therefore whether
    // the participants are worth loading at all.
    //
    // `isNew` distinguishes an insert from an update; the changed-field set says what
    // moved. An error is reported as its own event because clients surface it
    // differently from an ordinary update. What each kind carries, and at which priority,
    // is `MessageAnnouncements`, shared with the send path's match.
    let kind: MessageAnnouncements.Kind
    if change.changedFields.contains(.error), change.message.error != 0 {
      kind = .sendError
    } else {
      kind = change.isNew ? .newMessage : .updatedMessage
    }

    // ONE context for both payloads, with the participants only when a payload of this kind
    // carries them: on an update, which is most of the traffic on a busy chat, that query
    // is not run.
    guard
      let relations = await hydrator.context(
        for: change.message, withParticipants: kind.loadsParticipants, deletion: change.deletion),
      let chat = relations.chats.first
    else { return nil }

    let event = MessageAnnouncements.event(
      kind, row: change.message, context: relations, serializer: serializer,
      echoing: deletionKeys(change.deletion))
    return Announcement(event: event, chatGUID: chat.guid)
  }

  /// `dateDeleted`, in epoch milliseconds like every other date, on the last event of a
  /// message whose row is gone.
  ///
  /// Beside the row rather than in it: chat.db has no such column, and a client's own copy of
  /// a message has this field, so one that is told applies it as it stands. The payload's
  /// `scheduleState` still says pending, because the row is as it was last seen.
  private static func deletionKeys(_ deletion: MessageDeletion?) -> [String: JSONValue] {
    guard let deletion else { return [:] }
    return ["dateDeleted": .int(Int(deletion.detectedAt.epochMilliseconds))]
  }

  /// Everything one detected change announces, in the order it goes out.
  ///
  /// Usually one message event. A group change also gets its own event — `participant-added`,
  /// `group-name-change`, `group-icon-changed` and the rest — and it goes FIRST, ahead of the
  /// `new-message` for the same row, which is the order the reference emits them in. Both
  /// are sent: the group event is what makes a client refile the chat (its roster, its name,
  /// its photo), and the `new-message` is the line in the transcript.
  package static func announcements(
    for change: MessageChange,
    serializer: MessageSerializer?,
    hydrator: inout EventHydrator
  ) async -> [Announcement] {
    var out: [Announcement] = []
    if let group = await groupAnnouncement(
      for: change, serializer: serializer, hydrator: &hydrator)
    {
      out.append(group)
    }
    if let message = await announcement(for: change, serializer: serializer, hydrator: &hydrator) {
      out.append(message)
    }
    return out
  }

  /// The group event a row announces, by its `item_type` and `group_action_type`, or nil.
  ///
  /// The six pairs the reference maps, and only those. Every other pair is nil, and that
  /// includes `3/3`: a group-photo row with no sender that Messages writes again, under the
  /// GUID it already has, when it resends a group's photo. The reference announces it as a
  /// `new-message` and nothing else, and so does this server.
  ///
  /// A row with text is never a group change: the reference takes only rows whose text is
  /// empty, and every group row Messages writes has none.
  package static func groupEventName(for message: IMessageRow) -> EventName? {
    guard (message.text ?? "").isEmpty else { return nil }
    switch (message.itemType, message.groupActionType) {
    case (1, 0): return .participantAdded
    case (1, 1): return .participantRemoved
    case (2, _): return .groupNameChange
    case (3, 0): return .participantLeft
    case (3, 1): return .groupIconChanged
    case (3, 2): return .groupIconRemoved
    default: return nil
    }
  }

  /// The group event for a newly inserted group-change row, or nil.
  ///
  /// New rows only: a group change happens once, and the read receipt or delivery flag
  /// that later moves on the same row is not a second rename. The reference keys its own
  /// once-only on the ROWID, which is what `isNew` already is here.
  ///
  /// The socket gets the chats WITH their participants; push and webhooks get the
  /// notification shape, without participants for a rename. Always normal priority. Both are
  /// `MessageAnnouncements.Kind.groupChange`'s.
  package static func groupAnnouncement(
    for change: MessageChange,
    serializer: MessageSerializer?,
    hydrator: inout EventHydrator
  ) async -> Announcement? {
    guard change.isNew, let serializer, let name = groupEventName(for: change.message) else {
      return nil
    }
    let kind = MessageAnnouncements.Kind.groupChange(name)
    guard
      let relations = await hydrator.context(
        for: change.message, withParticipants: kind.loadsParticipants),
      let chat = relations.chats.first
    else { return nil }
    let event = MessageAnnouncements.event(
      kind, row: change.message, context: relations, serializer: serializer)
    return Announcement(event: event, chatGUID: chat.guid)
  }

  /// `read` is the literal `true` because only an INCREASE is detected; `false` comes from
  /// `ChatInterface.markUnread`, which is the only thing that knows a chat went unread.
  ///
  /// The GUID is the row's own, as chat.db stores it, never rebuilt: a client matches it
  /// against the chats this server has already sent it.
  package static func event(forChatRead mark: ChatReadMark) -> ServerEvent {
    .chatReadStatusChanged(chatGUID: mark.guid, read: true, lastRead: mark.lastRead)
  }
}
