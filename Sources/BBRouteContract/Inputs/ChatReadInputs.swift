//  ChatReadInputs
//  What the chat reads take: the conversation list, one conversation's messages, one chat by
//  GUID, and the count.

import BBCore
import Foundation

/// `GET chat/:guid/message`.
package enum ChatMessagesInput {
  package static let with = RelationListInput.with(
    "`handle`, `chat`/`chats`, `attachment`/`attachments`, "
      + "`message.attributedBody`, `message.messageSummaryInfo`, `message.payloadData`, "
      + "`appPayload` (an iMessage-app balloon's payload, decoded)"
  )
  .rules(.string)
  // DESC before ASC here and ASC before DESC on `message/query`, as the two rule sets are
  // written: the order is invisible to `in`.
  package static let sort = InputField.string("sort", in: .query)
    .rules(.string, .inList(["DESC", "ASC"]))
    .described("Sort direction by date.", allowed: ["ASC", "DESC"], default: "DESC")
  package static let after = InputField.date("after", in: .query)
    .rules(.numeric, .min(0))
    .described("Only rows after this instant, in epoch MILLISECONDS.")
  package static let before = InputField.date("before", in: .query)
    .rules(.numeric, .min(1))
    .described("Only rows before this instant, in epoch MILLISECONDS.")
  /// Ours; see `MessageReader.Query.dateField(named:)`, which refuses anything else.
  package static let dateField = InputField.string("dateField", in: .query)
    .described(
      "Which date `after` and `before` bracket: when it was sent, delivered, read, either of "
        + "those two (`updated`), edited, or unsent (`retracted`). A row whose chosen date is "
        + "unset is never inside the window. Anything outside the six is a 400.",
      allowed: ["created", "delivered", "read", "updated", "edited", "retracted"],
      default: "created")
  package static let offset = PagingInput.offset.rules(.numeric, .min(0))
  package static let limit = PagingInput.limit.rules(.numeric, .min(1), .max(1000))

  package static let input = RouteInput(
    Self.self, validates: .query, [with, sort, after, before, dateField, offset, limit])
}

/// `GET chat/:guid`.
package enum ChatFindInput {
  package static let with = RelationListInput.with("`participants`, `lastmessage`")

  package static let input = RouteInput(Self.self, [with])
}

/// `GET chat/count`.
package enum ChatCountInput {
  /// Absent is true: archived conversations are counted unless a client says otherwise.
  package static let includeArchived = InputField.boolean("includeArchived", .truthy, in: .query)
    .described(
      "Count archived conversations too. Absent, they are counted; present, it is truthy: "
        + "`1`, `true`, `yes` or a bare `?includeArchived` count them, and any other value "
        + "(`false`, `0`) leaves them out.", default: "true")

  package static let input = RouteInput(Self.self, [includeArchived])
}

/// `POST chat/query`.
///
/// POST rather than GET because the reference made it POST, so its filters are a body.
package enum ChatQueryInput {
  package static let with = InputField.value("with")
    .rules(.array)
    .documented(as: .array(of: .string))
    .described(
      "Relations to load. `lastmessage` (or `last-message`) is the only one this route reads: "
        + "participants are ALWAYS loaded here, which is the opposite of `GET /chat/{guid}`, "
        + "where they are loaded only when asked for. A client that reads an empty participant "
        + "list as \"this chat is not real\" is the reason that asymmetry is worth knowing.")
  package static let guid = InputField.string("guid")
    .described(
      "Scope the page to one conversation. `metadata.total` then counts what the filter "
        + "matched rather than the whole table.")
  package static let sort = InputField.string("sort")
    .rules(.string, .inList(["lastmessage"]))
    .described(
      "`lastmessage`, the only accepted value, orders by the most recent message. Asking for "
        + "the `lastmessage` relation and giving no sort selects it anyway, so the two halves "
        + "of a conversation list cannot disagree about the order.")
  package static let offset = InputField.integer("offset", .parseInt)
    .rules(.numeric, .min(0))
    .described("Chats to skip before the page. Defaults to 0.")
  package static let limit = InputField.integer("limit", .parseInt)
    .rules(.numeric, .min(1), .max(1000))
    .described("Page size, 1 to 1000 inclusive. Defaults to 1000.")
  package static let includeArchived = InputField.boolean("includeArchived")
    .described(
      "Defaults to true. Send false to leave archived conversations out of both the page and "
        + "the total.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      JSONBodyDocumentation(
        summary:
          "Pages the conversation list. Every field is optional: an empty body answers with "
          + "the first 1000 chats. `metadata` carries `total` (chats matching the filter, not "
          + "the size of the table), `count`, `limit` and `offset`.",
        examples: [
          BodyExample(
            "conversation-list",
            "A page of the conversation list.",
            "What a client builds its chat list from: the newest message on each "
              + "conversation, ordered by it. Page with `offset` until `metadata.count` is "
              + "zero.",
            .obj([
              ("with", .array([.string("lastmessage")])),
              ("sort", .string("lastmessage")),
              ("limit", .int(100)),
              ("offset", .int(0)),
            ])),
          BodyExample(
            "one-conversation",
            "One conversation, by its GUID.",
            "Scoped with `guid` rather than read through `GET /chat/{guid}`, because this "
              + "route loads participants without being asked and that one does not.",
            .obj([
              ("guid", .string("iMessage;-;+15551234567")),
              ("with", .array([.string("lastmessage")])),
            ])),
        ],
        required: false)),
    [with, guid, sort, offset, limit, includeArchived])
}
