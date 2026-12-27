//  SentMessages
//  Waiting for the row a send or a mutation produced, and announcing it.
//
//  Every operation that hands Messages something to write answers with the row Messages
//  wrote: a send, a reaction, a sticker, an app balloon, a poll, an edit, an unsend. They are
//  six interfaces with six helper roles between them and one wait, so the wait is its own
//  type rather than a member of one of them: an interface that needs it holds one, and none
//  has to carry another's helper roles to reach it.
//
//  It reads through the family's one `MessageReader`, so the rows it loads come through the
//  same attachment-metadata cache as every listing.

import BBCore
import BBEvents
import BBIMessage
import BBSerialization
import Foundation
import Logging

struct SentMessages: Sendable {
  private let reader: MessageReader
  /// Where a send announces the row it produced (`announceMatch`). Optional: an interface
  /// built for a test or a one-off read publishes nothing.
  private let events: EventBus?
  private let logger: Logger

  init(reader: MessageReader, events: EventBus?, logger: Logger) {
    self.reader = reader
    self.events = events
    self.logger = logger
  }

  // MARK: - Hydrating a send
  //
  // A send answers with the MESSAGE, not with an identifier. That is the reference's
  // contract on all three send routes: a client reads back the text, the date, the handle
  // and the chats it just sent to.
  //
  // Messages writes the row ASYNCHRONOUSLY, so the row is not there when the send call
  // returns. Both backends need a bounded wait, and they need different ones:
  //
  //   - The Private API reports the GUID Messages assigned, so the wait is a lookup by GUID.
  //   - AppleScript reports nothing but the chat it resolved, so the wait is a search for a
  //     message we sent, to that chat, with that text, since just before we asked.
  //
  // The reference does the same two things by different means: a MessagePromise registered
  // with its message manager, resolved either by GUID or by a text match on the next poll of
  // `chat.db`. The shape below is the same idea without the manager: this server has one
  // caller waiting on one row, and a promise registry would be machinery for a queue of one.

  /// How long to wait for a sent row, and how eagerly to look.
  ///
  /// 250 ms, then ×1.5, to a 60-second ceiling. Two of those three come from
  /// `resultAwaiter`'s defaults (`initialWaitMs = 250`, `waitMultiplier = 1.5`); the ceiling
  /// does NOT. `resultAwaiter` defaults `maxWaitMs` to 30_000, and the reference's send path
  /// overrides it to 60_000 explicitly (`const maxWaitMs = 60000`), which is why `mutation`
  /// below is thirty and this is sixty. An earlier version of this comment called all three
  /// "the defaults", which would have made a change to the ceiling look like a no-op.
  ///
  /// Kept because the thing being waited on is the same and its timing is Apple's. The
  /// backoff matters more than it looks: a tight loop against `chat.db` while Messages is
  /// mid-write is the read pattern most likely to sit behind its lock.
  ///
  /// 60 seconds fits inside the route's 300-second response timeout, so a slow send answers
  /// slowly rather than being cut off with no body at all.
  struct SendHydrationPolicy: Sendable {
    var initialDelay: Duration = .milliseconds(250)
    var multiplier: Double = 1.5
    var limit: Duration = .seconds(60)

    static let standard = SendHydrationPolicy()

    /// For an edit, an unsend or a notify: the reference allows these THIRTY seconds where a
    /// send gets sixty: these call `resultAwaiter` without overriding `maxWaitMs`, so they
    /// get its 30_000 default. Transcribed rather than unified: the wait is for a column to move
    /// on a row that already exists, which is a faster thing to happen than a row being
    /// written, and halving the ceiling halves how long a client hangs when it never does.
    static let mutation = SendHydrationPolicy(limit: .seconds(30))

    /// The waits between looks: `initialDelay`, growing by `multiplier`, until they total
    /// `limit`.
    var schedule: RetrySchedule {
      .exponential(from: initialDelay, by: multiplier, budget: limit)
    }
  }

  /// Waits for the row behind a Private API send and loads it the way the reference does:
  /// with its handle and its chats, without the chats' participants.
  ///
  /// Returns nil on timeout, or when `chat.db` cannot be read, rather than throwing. **The
  /// send already happened.** Turning a slow write or a failed read into a 500 would tell a
  /// client its message failed when it is on its way, and the client would send it again,
  /// which is the one failure mode worth more than a complete response body. See
  /// `awaitJoined`.
  func awaitSentMessage(
    guid: String, policy: SendHydrationPolicy = .standard
  ) async throws -> MessageReader.MessageProjection? {
    try await awaitJoined(policy: policy) {
      try await self.reader.find(guid: guid, query: Self.sendQuery)
    }
  }

  /// Waits for the row AND for its `chat_message_join`: they do not arrive together.
  ///
  /// MEASURED against a live send: Messages writes the `message` row first and joins it to
  /// the chat a moment later, so a wait that stops at "the row exists" answers with
  /// `chats: []`. The reference's recorded send carries the chat, and a client reads it to
  /// place the message it just sent: an empty array puts it nowhere.
  ///
  /// Invisible to every test that does not go through Messages: a fixture database has its
  /// joins already written, so the race cannot occur there.
  ///
  /// On timeout it answers with the last row it saw, joins or not. A message with no chats
  /// is a worse answer than one with them and a far better answer than none: the send
  /// happened either way.
  ///
  /// **A read that FAILS ends the wait the same way, and is not an error.** Every caller has
  /// already had the send accepted by Messages, so a throw from here would be a 500 for a
  /// message that is on its way, and a client shown a failed send offers to send it again:
  /// a duplicate in somebody else's conversation, which no response body is worth. The
  /// answer is the one a timeout gives, the identifiers the backend reported
  /// (`serialize(_:tempGUID:)`), with a 200.
  ///
  /// Not what the reference sends here, and knowingly. Its send path reads the row inside
  /// `resultAwaiter` with nothing catching a throw (`sendMessagePrivateApi`), so its router
  /// answers 500 `iMessage Error` "Message Send Error" (`sendText`'s final `catch`), and it
  /// answers its timeout with a 500 too, which this server already does not. The status for
  /// "sent, but not read back" is the one outcome where matching the reference costs the
  /// person more than diverging. The client's `Message.fromMap` defaults every key it reads,
  /// so the minimal body parses as the sent message; a 500 takes it to
  /// `_finalizeOutgoingFailure` in its outgoing message handler, which marks the message
  /// failed. No third answer exists for a client that cannot be changed: the
  /// `returnSuccessOrError` of its HTTP service succeeds on exactly 200, so a 202 or any
  /// other "accepted" status is a failure to it too.
  ///
  /// It stops at the first failure rather than polling on: the read already waited out
  /// `ReadOnlyDatabase`'s busy timeout, so what is left is a database this request will not
  /// be able to read, and a minute of retries would only make the client wait for the same
  /// answer. Cancellation still propagates: that request is over.
  private func awaitJoined(
    policy: SendHydrationPolicy,
    _ load: () async throws -> MessageReader.MessageProjection?
  ) async throws -> MessageReader.MessageProjection? {
    var lastSeen: MessageReader.MessageProjection?
    let joined: MessageReader.MessageProjection?
    do {
      joined = try await poll(policy: policy) {
        guard let projection = try await load() else { return nil }
        lastSeen = projection
        return projection.relations.chats.isEmpty ? nil : projection
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      // Warning, not debug: the send succeeded and the response does not show it, so this
      // line is the only place the reason survives. The error is the database's, which names
      // a table or a column and never a value.
      logger.warning(
        "Sent message could not be read back; answering with the identifiers the send reported",
        metadata: [
          "rowSeen": .stringConvertible(lastSeen != nil),
          "error": .string(String(describing: error)),
        ])
      return lastSeen
    }
    if joined == nil {
      // The silent sixty seconds. The send happened; what the client gets back is the
      // bare identifiers, or a row with `chats: []`, and this is the only record of why.
      logger.debug(
        "Sent message did not appear joined to its chat before the deadline",
        metadata: [
          "rowSeen": .stringConvertible(lastSeen != nil),
          "limitS": .stringConvertible(Int(policy.limit.seconds)),
        ])
    }
    return joined ?? lastSeen
  }

  /// The AppleScript equivalent: no GUID to look up, so the row is identified by what was
  /// sent and where.
  ///
  /// `sentAfter` is stamped ten seconds before the send, matching the reference's own offset:
  /// Messages' `date` is not reliably later than the moment we asked, and a window that
  /// starts exactly at the send misses a row Messages back-dated by a second.
  ///
  /// Ambiguity is resolved toward the NEWEST match, and it is genuinely ambiguous: two
  /// identical messages to the same chat inside the window are indistinguishable. That is
  /// the same limit the reference has, for the same reason, and it is why the Private API
  /// path is preferred whenever it is available.
  func awaitSentMessage(
    inChat chatGUID: String, text: String, sentAfter: Date,
    policy: SendHydrationPolicy = .standard
  ) async throws -> MessageReader.MessageProjection? {
    try await awaitJoined(policy: policy) {
      let rows = try await self.reader.messageReads.messages(
        MessageQuery(
          chatGUID: chatGUID, after: sentAfter, limit: 25,
          ascending: false, onlyFromMe: true
        )
      )
      // `universalText()`, NOT the `text` column. MEASURED against a live AppleScript send:
      // Messages writes the row with `text` NULL and the words only in `attributedBody`,
      // and it stays that way: the API's own `text` field is `universalText()` for exactly
      // this reason. Matching the raw column meant this never matched at all: every
      // AppleScript send waited out the full sixty seconds and fell back to the identifier.
      //
      // Invisible to any fixture, because a fixture database has `text` populated. The
      // reference matches on its own `universalText()` for the same reason.
      guard let row = rows.first(where: { $0.universalText() == text }) else { return nil }
      return try await self.reader.project([row], query: Self.sendQuery).first
    }
  }

  /// The newest message we sent to a chat inside the window, whatever its text.
  ///
  /// For the AppleScript attachment send, which has no text to match on.
  func awaitNewestSentMessage(
    inChat chatGUID: String, sentAfter: Date, policy: SendHydrationPolicy = .standard
  ) async throws -> MessageReader.MessageProjection? {
    try await awaitJoined(policy: policy) {
      let rows = try await self.reader.messageReads.messages(
        MessageQuery(
          chatGUID: chatGUID, after: sentAfter, limit: 1,
          ascending: false, onlyFromMe: true
        )
      )
      guard let row = rows.first else { return nil }
      return try await self.reader.project([row], query: Self.sendQuery).first
    }
  }

  /// Ten seconds before now: the reference's own offset, and it is load-bearing.
  ///
  /// Messages' `date` column is not reliably later than the moment the send was asked for,
  /// so a window opening at the send misses rows it back-dated. The cost of the slack is
  /// that a message sent to the same chat in the last ten seconds can be matched instead,
  /// which is why the text match narrows it and why the Private API path does not use this
  /// at all.
  static func hydrationWindowStart() -> Date { Date().addingTimeInterval(-10) }

  /// What a send's response carries: the handle, the chats, and the attachments WITH their
  /// metadata.
  ///
  /// Matches `getMessage(guid, withChats: true, withParticipants: false)` at the reference's
  /// send call sites, serialized under `DEFAULT_ATTACHMENT_CONFIG`, whose `loadMetadata` is
  /// true, which is where `height`, `width` and `metadata` come from.
  ///
  /// Attachments are included even though a text send has none and an attachment send's row
  /// is written before its transfer completes: the reference's recorded attachment send
  /// carries the attachment, its dimensions and its `transferState`, and a client uses them
  /// to render what it just sent. A text send simply gets `[]`, which costs one query.
  static let sendQuery = MessageReader.Query(
    withChats: true, withAttachments: true, withHandle: true, withAttachmentMetadata: true
  )

  /// Not `@Sendable`: the loop runs sequentially in one task, and the callers need to keep
  /// hold of the best answer seen so far; see `awaitSentMessage`, whose fallback depends on
  /// capturing a mutable local.
  /// The editor's waits use it directly: an edit and a notify each watch a column move on a
  /// row that already exists.
  func poll(
    policy: SendHydrationPolicy,
    _ attempt: () async throws -> MessageReader.MessageProjection?
  ) async throws -> MessageReader.MessageProjection? {
    try await BBCore.poll(policy.schedule) { _ in try await attempt() }
  }

  /// Waits for a row's `dateEdited` to move past what it was, then loads it.
  ///
  /// Nil on timeout, like a send's hydration and for the same reason: the edit was accepted
  /// by Messages, and answering 500 would tell a client its edit failed when it did not.
  func mutated(guid: String, past previous: AppleTimestamp?) async throws
    -> MessageSender.SendOutcome
  {
    // Compared as RAW values, with unset counting as zero: the reference's
    // `(data?.dateEdited ?? 0) <= currentEditDate`. Both readings come from the same
    // database in the same unit, so this is exact, and it sidesteps the fact that
    // `AppleTimestamp.date` is optional precisely because zero means "never" rather than
    // 2001-01-01.
    let before = previous?.rawValue ?? 0
    let edited: MessageReader.MessageProjection?
    do {
      edited = try await poll(policy: .mutation) {
        guard let projection = try await self.reader.find(guid: guid, query: Self.sendQuery) else {
          return nil
        }
        return (projection.row.dateEdited?.rawValue ?? 0) > before ? projection : nil
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      logger.warning(
        "Edited message could not be read back; answering with the identifier Messages accepted",
        metadata: [
          "guid": .string(guid),
          "error": .string(String(describing: error)),
        ])
      edited = nil
    }
    return MessageSender.SendOutcome(backend: .privateAPI, messageGUID: guid, message: edited)
  }

  // MARK: - The two lines a send writes

  /// "Sending message", once the backend is decided. The chat is redacted (a direct chat's
  /// GUID is the other party's address); the text, subject and file path never appear,
  /// only their size and whether they were given.
  func logSending(
    _ kind: String, backend: MessageSender.SendBackend, chat: String, extra: Logger.Metadata = [:]
  ) -> ContinuousClock.Instant {
    var metadata: Logger.Metadata = [
      "kind": .string(kind),
      "backend": .string(backend.rawValue),
      "chat": .string(Redaction.chatGUID(chat)),
    ]
    metadata.merge(extra) { _, new in new }
    logger.debug("Sending message", metadata: metadata)
    return .now
  }

  /// "Message sent", with what the backend reported and whether the row was hydrated in
  /// time. `hydrated: false` beside a GUID is the deadline case `awaitJoined` logs.
  func logSent(_ outcome: MessageSender.SendOutcome, since started: ContinuousClock.Instant)
    -> MessageSender.SendOutcome
  {
    logger.debug(
      "Message sent",
      metadata: [
        "backend": .string(outcome.backend.rawValue),
        "guid": .string(outcome.messageGUID ?? "-"),
        "hydrated": .stringConvertible(outcome.message != nil),
        "ms": .stringConvertible((ContinuousClock.now - started).milliseconds),
      ])
    return outcome
  }

  /// The end of every send: the "Message sent" line, then the matched message announced.
  func finished(
    _ outcome: MessageSender.SendOutcome, since started: ContinuousClock.Instant, tempGUID: String?
  ) async -> MessageSender.SendOutcome {
    await announceMatch(logSent(outcome, since: started), tempGUID: tempGUID)
    return outcome
  }

  /// Publishes the message a send produced, carrying the client's `tempGuid`, so the client
  /// can swap its placeholder for the real row as soon as the row exists.
  ///
  /// The reference's message match (`emitMessageMatch` and `emitMessageError`): when a send
  /// it is awaiting is matched to a row, it emits `new-message` with `tempGuid` added (to the
  /// socket, FCM and webhooks), or `message-send-error` with it when the row carries an
  /// error. That is IN ADDITION to the plain event the chat.db watcher emits for every new
  /// row. Without it a client sees the plain `new-message` first, cannot tell it is the
  /// message it is waiting on, and draws it a second time when the HTTP reply arrives more
  /// than its half-second match window later.
  ///
  /// Published before the HTTP reply is returned, so it is not later than the reply.
  /// Nothing is published without a `tempGuid` (there is nothing to match) or without the row
  /// (hydration timed out): the reply still carries `tempGuid` and the identifiers then.
  /// The reference matches on text and attachment sends; multipart is matched here too,
  /// because a client sends mentions and formatted text through it and meets the same race.
  func announceMatch(_ outcome: MessageSender.SendOutcome, tempGUID: String?) async {
    guard let events, let tempGUID, !tempGUID.isEmpty, let message = outcome.message else {
      return
    }
    await events.emit(
      reader.announcement(
        .sendMatch(failed: MessageReader.sendFailed(outcome)), of: message,
        echoing: ["tempGuid": .string(tempGUID)]))
  }
}
