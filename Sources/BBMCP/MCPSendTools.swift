//  MCPSendTools
//  The tools that send: a text message now, a file, a text message later, and a tapback on a
//  message; and what the tools in `MCPMessageTools` and `MCPPollTools` share with them.
//
//  **None decides whether it may send.** Each is an `MCPSendingTool`, which hands the send to
//  `MCPSendGate`; that applies the sending rules in their one order and is the only caller
//  of a send. A rule written into a tool here would hold for that tool alone.
//
//  **Identifiers, and as little free text as a send can have.** Each takes a `chat_id` a
//  read returned, never an address, so none can start a conversation or reach a new person
//  (`MCPChatTools` can, under a grant of its own).
//  Text is at most `textLimit` characters, and what it carries besides its words is
//  `MCPOutgoingText`. It is cleaned as a read's is (`messageText(_:)`), so what is sent is
//  what the person who reads the alert, or the message, can see. A reaction is a named one or
//  a single emoji, and a `message_id` anywhere has to be a message in the chat named beside
//  it, or a token confined to one chat could act in another.
//
//  **A scheduled message is a send decided now and made later.** `schedule_message` meets
//  every rule when it is queued and spends the rate limit then, so a model cannot queue more
//  than its hourly number in an hour. A `client_request_id` repeated within ten minutes
//  queues nothing and answers the first call's message. The time must carry its UTC offset
//  (`instant(_:)`): a time without one would be read in a zone the model guessed, and a wrong
//  guess sends at the wrong hour to real people. It must be `scheduleLead` to
//  `scheduleHorizon` ahead. What is queued is an ordinary scheduled message, which the app's
//  Scheduled Messages page lists and can delete, marked as the token's: when it comes due the
//  scheduler asks again whether Allow Sending is on and the token still holds the send grant,
//  and fails it with the reason if not (`ScheduledMessageService`).
//
//  **A file is named, never located.** `send_attachment` takes the name of a file in one
//  folder of the server's (`OutgoingFiles`), and no path: the server can open files the
//  assistant's own program cannot, and a path would lend it that.
//
//  Each is listed only while Allow Sending is on, and `react_to_message` only while the
//  Private API helper is connected, so a model is not shown a tool it cannot use. Called
//  anyway, each is refused by the same rule that hid it.

import BBCore
import BBInterfaces
import Foundation

package enum MCPSendTools {

  /// The longest text one message may carry.
  package static let textLimit = 2_000
  static let identifierLimit = 1...200
  static let requestIdentifierLimit = 1...128

  static let output = MCPSchema.object(
    [
      "message_id": MCPSchema.nullableString(
        "Identifies the message that was sent. Null when Messages has not reported it yet."),
      "sent_at": MCPSchema.nullableString("When it was sent, as an ISO 8601 timestamp."),
      "chat_id": MCPSchema.string("The chat it was sent to."),
      "duplicate": MCPSchema.boolean(
        "True when this call repeated an earlier client_request_id: nothing was sent again, "
          + "and this is the first call's result."),
      "error_code": MCPSchema.nullableInteger(
        "Messages' error code when it could not deliver the message, which then shows in "
          + "Messages as Not Delivered. Null when it reported none by the time this answered."),
    ], required: ["message_id", "sent_at", "chat_id", "duplicate", "error_code"])

  /// A message's `text`, without what its reader could not see (`MCPTextSanitizer`).
  ///
  /// A model steered by something it read could otherwise hide words in a message, spelled
  /// in invisible characters, and send them to a chat it is allowed to: nobody reading the
  /// alert or the message would see them, and the recipient's software would. Text that is
  /// nothing but such characters is refused, as empty text is.
  static func messageText(_ arguments: MCPArguments) throws -> String {
    let raw = try arguments.requiredString("text", length: 1...textLimit)
    let text = MCPTextSanitizer.clean(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else {
      throw MCPToolFailure("`text` has no characters a reader could see.")
    }
    return text
  }

  static let requestIdentifier = MCPSchema.string(
    "Your own identifier for this send. If a call times out, repeat it with the same value "
      + "and the message is not sent twice.",
    length: requestIdentifierLimit)

  // MARK: - send_message

  package static let sendMessage = MCPSendingTool(
    name: "send_message",
    title: "Send Message",
    description: "Sends a text message to an existing chat in Messages, as the person whose "
      + "Mac this is. The message goes to real people and cannot be taken back, so send "
      + "only what you were asked to send. Takes a chat_id from list_chats; to text somebody "
      + "with no chat yet, use start_chat if you have it. At most 2,000 characters. It can also be "
      + "a reply to a message, carry an effect, or have styled words.",
    inputSchema: MCPSchema.object(
      [
        "chat_id": MCPSchema.string("The chat to send to, from list_chats."),
        "text": MCPSchema.string("The message's text.", length: 1...textLimit),
        "client_request_id": requestIdentifier,
      ].merging(MCPOutgoingText.schema, uniquingKeysWith: { first, _ in first }),
      required: ["chat_id", "text"]),
    annotations: .send,
    reference: "Sends text to an existing chat. With the Private API it can also be a reply, "
      + "carry an effect, style or animate words, and show a link preview. Answers the new message's `message_id` and `sent_at`. Listed only "
      + "while **Allow Sending** is on",
    content: { call, chat in
      try await MCPOutgoingText.read(call.arguments, in: chat, target: call.target)
    },
    send: { try await $0.target.sendText($1, toChat: $0.chatID) },
    expected: { MCPExpectedSend(text: $0.text, chatRow: $1.row) }
  ).tool

  // MARK: - send_attachment

  package static let sendAttachment = MCPSendingTool(
    name: "send_attachment",
    title: "Send Attachment",
    description: "Sends a file of any kind, such as a picture, a PDF or a video, to an "
      + "existing chat in Messages, as the person whose Mac this is. The file goes to real "
      + "people and cannot be taken back, so send only what you were asked to send. The "
      + "file must be in one folder on the server's Mac, which get_server_status reports as "
      + "attachment_folder: copy it there first, then pass its name. An attachment you saved "
      + "with save_attachment is there already. A path is refused. One "
      + "file per call, at most 100 MB, with no text beside it: use send_message for words. "
      + "The recipient sees the file's name. Takes a chat_id from list_chats.",
    inputSchema: MCPSchema.object(
      [
        "chat_id": MCPSchema.string("The chat to send to, from list_chats."),
        "file_name": MCPSchema.string(
          "The file's name in attachment_folder, such as menu.pdf. Not a path.", length: 1...255),
        "client_request_id": requestIdentifier,
      ], required: ["chat_id", "file_name"]),
    annotations: .send,
    reference: "Sends one file of any kind, at most 100 MB, to an existing chat. The file has "
      + "to be in the folder `get_server_status` reports as `attachment_folder`; a path, a "
      + "link and a folder are refused. Answers the new message's `message_id` and `sent_at`. "
      + "Listed only while **Allow Sending** is on",
    isAvailable: { await $0.sending.target.outgoingFolder() != nil },
    content: { call, _ in
      let name = try call.arguments.requiredString("file_name", length: 1...255)
      return try await outgoingFile(
        named: name, for: call.context.caller.clientID, target: call.target)
    },
    send: { try await $0.target.sendFile(named: $1.name, toChat: $0.chatID) },
    // Messages writes a file sent alone with no words, only its placeholder.
    expected: { _, chat in MCPExpectedSend(text: "", chatRow: chat.row) }
  ).tool

  /// - Throws: `MCPToolFailure` naming the folder, so a model that guessed a path can correct
  ///   the call.
  private static func outgoingFile(
    named name: String, for client: String, target: any MCPSendTarget
  ) async throws -> OutgoingFiles.File {
    do {
      let file = try await target.outgoingFile(named: name)
      // Saved for another token, which may read chats this one may not.
      if let owner = file.savedFor, owner != client { throw OutgoingFiles.Refusal.missing }
      return file
    } catch let refusal as OutgoingFiles.Refusal {
      let folder = await target.outgoingFolder()
      throw MCPToolFailure(
        refusal.body + (folder.map { " The folder is \($0)." } ?? "") + " Nothing was sent.")
    }
  }

  // MARK: - schedule_message

  /// The least time ahead a message may be scheduled. The scheduler looks for due messages
  /// once a minute, so a time nearer than that is a send now by another name.
  package static let scheduleLead: TimeInterval = 60
  /// The furthest ahead a message may be scheduled. Revoking the token stops a message it
  /// queued, but what a person asked for a month ago is not what they would ask for today.
  package static let scheduleHorizon: TimeInterval = 30 * 86_400

  private static let scheduleOutput = MCPSchema.object(
    [
      "scheduled_message_id": MCPSchema.nullableString(
        "Identifies the scheduled message to cancel_scheduled_message."),
      "scheduled_with": MCPScheduler.schema,
      "scheduled_for": MCPSchema.nullableString("When it will be sent, as an ISO 8601 UTC time."),
      "scheduled_for_local": MCPSchema.nullableString(
        "The same time in this Mac's time zone, with its offset, to confirm with the person."),
      "chat_id": MCPSchema.string("The chat it will be sent to."),
      "duplicate": MCPSchema.boolean(
        "True when this call repeated an earlier client_request_id: nothing was scheduled "
          + "again, and this is the first call's result."),
    ].merging(MCPRepetition.output) { $1 },
    required: [
      "scheduled_message_id", "scheduled_with", "scheduled_for", "scheduled_for_local", "chat_id",
      "duplicate",
    ] + MCPRepetition.output.keys.sorted())

  package static let scheduleMessage = MCPSendingTool(
    name: "schedule_message",
    title: "Schedule Message",
    description: "Schedules a text message to an existing chat in Messages, to be sent later "
      + "as the person whose Mac this is. When the time comes it goes to real people, so "
      + "schedule only what you were asked to send, for the time you were asked. send_at is "
      + "an ISO 8601 date and time WITH its UTC offset, such as 2026-12-20T09:00:00-05:00, or "
      + "Z for UTC: work the offset out from the person's own time zone, and never leave it "
      + "off, because a time without one is refused. At least a minute and at most 30 days "
      + "ahead; it is sent within about a minute of that time. The result repeats the time "
      + "in this Mac's time zone so you can confirm it. Apple's Send Later holds it "
      + "when it can, and BlueBubbles otherwise: tell the person which, from scheduled_with, "
      + "because one BlueBubbles holds needs this Mac awake at that time. To repeat it, give repeat and "
      + "repeat_until, and only when the person asked for that: ask them when it should stop. "
      + "Takes a chat_id from list_chats; text only, at most 2,000 characters.",
    inputSchema: MCPSchema.object(
      [
        "chat_id": MCPSchema.string("The chat to send to, from list_chats."),
        "text": MCPSchema.string("The message's text.", length: 1...textLimit),
        "send_at": .object([
          "type": .string("string"),
          "format": .string("date-time"),
          "description": .string(
            "When to send it: an ISO 8601 date and time with its UTC offset or Z, such as "
              + "2026-12-20T09:00:00-05:00."),
        ]),
        "client_request_id": requestIdentifier,
      ].merging(MCPRepetition.input) { $1 }, required: ["chat_id", "text", "send_at"]),
    outputSchema: scheduleOutput,
    annotations: .send,
    reference: "Queues text for an existing chat, to be sent at `send_at`. Apple's Send Later "
      + "holds it when it can, and the server's own scheduler otherwise; `scheduled_with` says "
      + "which ([how it chooses](MCP.md#sending-a-file-and-scheduling)). "
      + "`send_at` must carry a UTC offset or `Z`, and be a minute to 30 days ahead. "
      + "`repeat` (`daily`, `weekly` or `monthly`) with `repeat_until` makes a series, which the "
      + "server always holds. Meets "
      + "every sending rule, and spends the send limit, when it is scheduled. One the server "
      + "holds is sent only if **Allow Sending** is still on and its token still holds the send "
      + "grant. Answers `scheduled_message_id` and `scheduled_for`. Listed only while "
      + "**Allow Sending** is on",
    content: { call, _ in
      let text = try messageText(call.arguments)
      let raw = try call.arguments.requiredString("send_at", length: 1...64)
      let sendAt = try scheduledTime(raw, now: call.now)
      return Scheduled(
        text: text, sendAt: sendAt,
        repeats: try MCPRepetition.read(call.arguments, startingAt: sendAt))
    },
    send: { call, content in
      try await call.target.schedule(
        content.text, toChat: call.chatID, at: content.sendAt, repeating: content.repeats,
        forClient: call.context.caller.clientID)
    },
    expected: { MCPExpectedSend(text: $0.text, chatRow: $1.row, dueAt: $0.sendAt) },
    result: { scheduledResult($0, chatID: $1) }
  ).tool

  private struct Scheduled: Sendable {
    let text: String
    let sendAt: Date
    let repeats: ScheduleInterface.Repeats?
  }

  /// The instant `raw` names, if it is inside the scheduling window from `now`.
  ///
  /// - Throws: `MCPToolFailure`, saying the form or the window and the server's time now, so
  ///   a model can correct the call.
  static func scheduledTime(_ raw: String, now: Date) throws -> Date {
    let current = "It is now \(ISO8601Timestamp.string(from: now)); nothing was scheduled."
    guard let date = instant(raw) else {
      throw MCPToolFailure(
        "`send_at` must be an ISO 8601 date and time with its UTC offset, such as "
          + "2026-12-20T09:00:00-05:00, or Z for UTC. A time without an offset is refused "
          + "because it would be read in the wrong time zone: work out the person's offset and "
          + "include it. " + current)
    }
    guard date.timeIntervalSince(now) >= scheduleLead else {
      throw MCPToolFailure(
        "`send_at` must be at least a minute from now. " + current)
    }
    guard date.timeIntervalSince(now) <= scheduleHorizon else {
      throw MCPToolFailure("`send_at` must be no more than 30 days from now. " + current)
    }
    return date
  }

  /// An RFC 3339 date and time, which always states its offset. Seconds may be left out;
  /// an offset may not. Nil for anything else, a date-time with no offset included.
  static func instant(_ raw: String) -> Date? {
    let text = raw.uppercased()
    let pattern = /(\d{4}-\d{2}-\d{2}T\d{2}:\d{2})(:\d{2}(?:\.\d{1,3})?)?(Z|[+-]\d{2}:\d{2})/
    guard let match = text.wholeMatch(of: pattern) else { return nil }
    let seconds = match.output.2.map(String.init) ?? ":00"
    return ISO8601Timestamp.date(from: "\(match.output.1)\(seconds)\(match.output.3)")
  }

  /// `date` in this Mac's time zone, with its offset.
  package static func localTimestamp(_ date: Date, in zone: TimeZone = .current) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = zone
    return formatter.string(from: date)
  }

  private static func scheduledResult(
    _ outcome: MCPSendGate.Outcome, chatID: String
  ) -> MCPToolOutput {
    func text(_ value: String?) -> JSONValue { value.map { .string($0) } ?? .null }
    let due = outcome.message.scheduledFor
    let fields: [String: JSONValue] = [
      "scheduled_message_id": text(outcome.message.id),
      "scheduled_with": text(outcome.message.scheduler?.rawValue),
      "scheduled_for": text(due.map { ISO8601Timestamp.string(from: $0) }),
      "scheduled_for_local": text(due.map { localTimestamp($0) }),
      "chat_id": .string(chatID),
      "duplicate": .bool(outcome.isRepeat),
    ]
    return MCPToolOutput(
      structured: .object(
        MCPRepetition.values(outcome.message.repeats).merging(fields) { $1 }), resultCount: 1)
  }

  // MARK: - react_to_message

  package static let reactToMessage = MCPSendingTool(
    name: "react_to_message",
    title: "React to Message",
    description: "Adds a tapback to a message in a chat, or takes one back, as the person "
      + "whose Mac this is. The other people in the chat see it. Give either reaction or "
      + "emoji.",
    inputSchema: MCPSchema.object(
      [
        "chat_id": MCPSchema.string("The chat the message is in."),
        "message_id": MCPSchema.string("The message to react to, from get_chat_messages."),
        "reaction": .object([
          "type": .string("string"),
          "description": .string("One of the standard tapbacks."),
          "enum": .array(MCPReaction.allCases.map { .string($0.rawValue) }),
        ]),
        "emoji": MCPSchema.string("Any one emoji instead. Needs macOS 15 or later."),
        "remove": MCPSchema.boolean(
          "Takes back the reaction this person added, which must be the one named.",
          default: false),
        "client_request_id": requestIdentifier,
      ], required: ["chat_id", "message_id"]),
    annotations: .send,
    reference: "Adds a tapback or any one emoji to a message in that chat, or takes it back. "
      + "Needs the Private API",
    isAvailable: hasPrivateAPI,
    content: { call, chat in
      let messageID = try call.arguments.requiredString("message_id", length: identifierLimit)
      let reaction = try reaction(call.arguments)
      try await requirePrivateAPI(call.target)
      _ = try await requireMessage(messageID, in: chat, target: call.target)
      return Reaction(reaction: reaction, messageID: messageID)
    },
    send: { call, content in
      try await call.target.react(
        content.reaction, toMessage: content.messageID, inChat: call.chatID)
    },
    expected: { content, chat in
      guard !content.reaction.isRemoval else { return nil }
      return MCPExpectedSend(
        kind: .reactionAdded, text: content.reaction.emoji ?? content.reaction.name,
        chatRow: chat.row)
    }
  ).tool

  private struct Reaction: Sendable {
    let reaction: MCPReactionRequest
    let messageID: String
  }

  private static func reaction(_ arguments: MCPArguments) throws -> MCPReactionRequest {
    let isRemoval = try arguments.boolean("remove", default: false)
    let name = try arguments.string("reaction", length: 1...32)
    let emoji = try arguments.string("emoji", length: 1...8)
    switch (name, emoji) {
    case (let name?, nil):
      guard let reaction = MCPReaction(rawValue: name) else {
        throw MCPToolFailure(
          "`reaction` must be one of: "
            + MCPReaction.allCases.map(\.rawValue).joined(separator: ", ") + ".")
      }
      return MCPReactionRequest(.named(reaction), isRemoval: isRemoval)
    case (nil, let emoji?):
      guard emoji.count == 1, let character = emoji.first, isEmoji(character) else {
        throw MCPToolFailure("`emoji` must be exactly one emoji.")
      }
      return MCPReactionRequest(.emoji(emoji), isRemoval: isRemoval)
    default:
      throw MCPToolFailure("Give either `reaction` or `emoji`, and not both.")
    }
  }

  /// Whether a person sees `character` as an emoji. A digit is one to Unicode only.
  private static func isEmoji(_ character: Character) -> Bool {
    let scalars = character.unicodeScalars
    guard let first = scalars.first, first.properties.isEmoji else { return false }
    return first.properties.isEmojiPresentation || scalars.count > 1
  }

  // MARK: - Shared

  @Sendable static func hasPrivateAPI(_ context: MCPToolContext) async -> Bool {
    await context.sending.target.privateAPIConnected()
  }

  static func requirePrivateAPI(_ target: any MCPSendTarget) async throws {
    guard await target.privateAPIConnected() else {
      throw MCPToolFailure(
        "This needs the Private API, which is not connected on this server, so nothing was "
          + "done. Plain text and files can still be sent. The person who runs the server can "
          + "set the Private API up in the server app.")
    }
  }

  /// The message `id` in `chat`. A token kept to one chat could otherwise act on a message
  /// in another by naming it.
  static func requireMessage(
    _ id: String, in chat: MCPChatReference, target: any MCPSendTarget
  ) async throws -> MCPTargetMessage {
    guard let message = try await target.message(id, in: chat) else {
      throw MCPToolFailure(
        "There is no message with that message_id in this chat. Use get_chat_messages to find "
          + "the message's identifier.")
    }
    return message
  }

  static func result(_ outcome: MCPSendGate.Outcome, chatID: String) -> MCPToolOutput {
    let errorCode = outcome.message.errorCode
    return MCPToolOutput(
      structured: .object([
        "message_id": outcome.message.id.map { .string($0) } ?? .null,
        "sent_at": outcome.message.sentAt.map { .string(ISO8601Timestamp.string(from: $0)) }
          ?? .null,
        "chat_id": .string(chatID),
        "duplicate": .bool(outcome.isRepeat),
        "error_code": errorCode.map { .int($0) } ?? .null,
      ]),
      preamble: errorCode.map(notDelivered), resultCount: 1)
  }

  /// Said ahead of the result, because a message id and a time read alone say the message
  /// went. It did not: it is in the chat, marked Not Delivered.
  static func notDelivered(_ code: Int) -> String {
    "Messages did not deliver this (error \(code)): it is in the chat marked Not Delivered. "
      + "Tell the person it was not sent. Do not send it again unless they ask."
  }
}
