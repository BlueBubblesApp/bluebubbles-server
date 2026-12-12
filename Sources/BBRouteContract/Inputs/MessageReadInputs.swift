//  MessageReadInputs
//  What the message reads take: the paged query with its `where` allowlist, one message by
//  GUID, and the three counts.
//
//  `POST message/query` is read by `MessageReader.Query.parse`, one layer down, which is
//  where these fields are read through; the rest are read by their handlers.

import BBCore
import Foundation

/// `with` in a query string: the relation list a read route loads alongside its rows.
///
/// Declared per route, because which relations a route honors is that route's decision,
/// and parsed by `RequestedRelations` wherever it is read.
package enum RelationListInput {
  /// The query-string `with`, documented with the relations `options` names.
  package static func with(_ options: String) -> InputField<String> {
    InputField.string("with", in: .query)
      .described(
        "Comma-separated relations to include. Matched as substrings, so `chat`, `chats` and "
          + "`chat.participants` all select the chat relation. Options: \(options).")
  }
}

/// `POST message/query`.
package enum MessageQueryInput {
  package static let with = InputField.value("with")
    .rules(.array)
    .documented(as: .array(of: .string))
    .described(
      "Relations to load. Matched as substrings, so `chat`, `chats` and "
        + "`chat.participants` all select the chat relation: `chat`, "
        + "`chat.participants`, `attachment`, `attachment.metadata`, `attributedBody`, "
        + "`messageSummaryInfo`, `payloadData`, `appPayload`. The sending handle is always "
        + "loaded and "
        + "needs no entry. Ask for `attributedBody` if you render text: an outgoing "
        + "message's `text` column is null on Ventura and newer and its words are in "
        + "there. `attachment.metadata` opens each file off disk, so it costs a probe "
        + "per attachment and is off unless asked for. `appPayload` adds, on an "
        + "iMessage-app balloon only, the decoded object `GET /api/v2/message/app/:guid` "
        + "answers, `session_id` and `url` included.")
  package static let convertAttachments = InputField.boolean("convertAttachments")
    .rules(.boolean)
    .described(
      "Accepted and carried, but no field of this response depends on it: an attachment "
        + "is converted when it is downloaded, not when a message is serialized. "
        + "Defaults to true.")
  package static let `where` = InputField.array("where")
    .rules(.array)
    .documented(
      as: .array(
        of: .object(properties: [
          InputProperty(
            "statement", .string,
            "One of the statements listed above. Matched on shape, so spacing and the "
              + "placeholder's name are yours: `message.ROWID>:since` is the same "
              + "filter as `message.ROWID > :startRowId`.", required: true),
          InputProperty(
            "args", .anything,
            "The bound values, keyed by placeholder name without its colon. An empty "
              + "object for a statement that binds nothing.", required: true),
        ]))
    )
    .described(
      "Filters, ANDed together, and applied to `metadata.total` as well as to the page. "
        + "Each entry is one statement from a fixed set; a statement outside it is "
        + "refused with a 400 quoting it back, never ignored. The set: "
        + "`message.ROWID > :x`, `message.ROWID <= :x`, "
        + "`message.is_from_me = :x` (0 or 1), "
        + "`message.text LIKE :x COLLATE NOCASE` (write your own `%` wildcards), "
        + "`message.guid IN (:...x)`, `message.associated_message_guid IS NULL`, "
        + "`chat.guid = :x`, `handle.id = :x`.")
  package static let sort = InputField.string("sort")
    .rules(.string, .inList(["ASC", "DESC"]))
    .described(
      "`DESC` for newest first, which is the default, or `ASC` for oldest first. Page a "
        + "sync with `ASC` so a message arriving mid-sync cannot shift a page you have "
        + "already read.")
  package static let after = InputField.date("after")
    .rules(.numeric, .min(0))
    .described("Only messages sent at or after this time, epoch MILLISECONDS. Inclusive.")
  package static let before = InputField.date("before")
    .rules(.numeric, .min(1))
    .described("Only messages sent at or before this time, epoch MILLISECONDS. Inclusive.")
  package static let dateField = InputField.string("dateField")
    .described(
      "Which date `after` and `before` bracket: `created` (the default, when it was "
        + "sent), `delivered`, `read`, `updated` (delivered or read, the window "
        + "`GET /message/count/updated` counts), `edited` or `retracted` (unsent). A "
        + "row whose chosen date is unset is never inside the window. Ours: a client "
        + "that was offline asks for what was delivered, read, edited or unsent since "
        + "its last sync, which `created` cannot answer. Anything else is a 400.")
  package static let chatGuid = InputField.string("chatGuid")
    .rules(.string)
    .described(
      "Scope the page to one conversation. A GUID that names no chat answers 200 with an "
        + "empty `data` and a message naming it, which is how a client tells \"no such "
        + "chat\" from \"no messages matching\".")
  package static let offset = InputField.integer("offset", .parseInt)
    .rules(.numeric, .min(0))
    .described("Rows to skip before the page. Defaults to 0.")
  // The recorded fixture: `{"limit": "not-a-number"}` is "The limit must be a number."
  package static let limit = InputField.integer("limit", .parseInt)
    .rules(.numeric, .min(1), .max(1000))
    .described("Page size, 1 to 1000 inclusive. Defaults to 100.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      JSONBodyDocumentation(
        summary:
          "Pages the message table. Every field is optional: an empty body answers with the "
          + "newest 100 messages across every conversation. `metadata` carries `total` (rows "
          + "matching every filter, not the size of the table), `count` (rows on this page), "
          + "`limit` and `offset`.",
        examples: examples, required: false)),
    [
      with, convertAttachments, `where`,
      InputDescriptor.rule("where.*.statement", [.required, .string]),
      InputDescriptor.rule("where.*.args", [.present]),
      sort, after, before, dateField, chatGuid, offset, limit,
    ])

  /// One sample per job a client sends this for: a transcript page, an incremental sync, a
  /// search, a query by sender and window, and a notification hydration.
  static let examples: [BodyExample] = [
    BodyExample(
      "recent-in-chat",
      "The newest page of one conversation.",
      "The relations a transcript needs, in one request. `attributedBody` is in the list "
        + "because an outgoing message's `text` column is null on Ventura and newer.",
      .obj([
        ("chatGuid", .string("iMessage;-;+15551234567")),
        (
          "with",
          .array([
            .string("chat"), .string("chat.participants"), .string("attachment"),
            .string("attributedBody"), .string("messageSummaryInfo"),
          ])
        ),
        ("limit", .int(25)),
        ("sort", .string("DESC")),
      ])),
    BodyExample(
      "incremental-sync",
      "One page of a fixed ROWID window.",
      "How a client catches up without re-reading what it already has. The top of the "
        + "window is pinned with `<=` so messages arriving mid-sync cannot shift the "
        + "pages under it; page until `metadata.count` is zero.",
      .obj([
        (
          "where",
          .array([
            .obj([
              ("statement", .string("message.ROWID > :startRowId")),
              ("args", .obj([("startRowId", .int(418_002))])),
            ]),
            // The top of the window is PINNED, so messages arriving mid-sync cannot
            // shift the pages under a client that is still reading them.
            .obj([
              ("statement", .string("message.ROWID <= :endRowId")),
              ("args", .obj([("endRowId", .int(420_679))])),
            ]),
          ])
        ),
        ("with", .array([.string("chat"), .string("attachment")])),
        ("sort", .string("ASC")),
        ("limit", .int(1000)),
        ("offset", .int(0)),
      ])),
    BodyExample(
      "search-one-chat",
      "A text search inside one conversation.",
      "Reactions and replies are excluded by `associated_message_guid IS NULL`, which is "
        + "what keeps a search result list from filling with tapbacks.",
      .obj([
        (
          "where",
          .array([
            .obj([
              ("statement", .string("message.text LIKE :term COLLATE NOCASE")),
              ("args", .obj([("term", .string("%dinner%"))])),
            ]),
            .obj([
              ("statement", .string("message.associated_message_guid IS NULL")),
              ("args", .obj([])),
            ]),
            .obj([
              ("statement", .string("chat.guid = :guid")),
              ("args", .obj([("guid", .string("iMessage;-;+15551234567"))])),
            ]),
          ])
        ),
        ("with", .array([.string("chat"), .string("attributedBody")])),
        ("limit", .int(50)),
      ])),
    BodyExample(
      "sent-by-me-to-one-handle",
      "This account's messages to one handle.",
      "Scoped to a time window as well. `after` and `before` are epoch milliseconds and "
        + "both bounds are inclusive.",
      .obj([
        (
          "where",
          .array([
            .obj([
              ("statement", .string("message.is_from_me = :fromMe")),
              ("args", .obj([("fromMe", .int(1))])),
            ]),
            .obj([
              ("statement", .string("handle.id = :address")),
              ("args", .obj([("address", .string("+15551234567"))])),
            ]),
          ])
        ),
        ("after", .int(1_788_400_000_000)),
        ("before", .int(1_788_486_400_000)),
        ("sort", .string("ASC")),
      ])),
    BodyExample(
      "hydrate-by-guid",
      "The messages behind a set of GUIDs.",
      "How a client fills in a push notification: the payload carries GUIDs, and this "
        + "turns them into rows without a second request per message.",
      .obj([
        (
          "where",
          .array([
            .obj([
              ("statement", .string("message.guid IN (:...guids)")),
              (
                "args",
                .obj([
                  (
                    "guids",
                    .array([
                      .string("4D50CFE4-87A5-49D6-9687-4A5D6C94A29B"),
                      .string("B1F0A7C2-5E3D-4A19-9C48-7D2E6B0F3A51"),
                    ])
                  )
                ])
              ),
            ])
          ])
        ),
        ("with", .array([.string("chat"), .string("attachment")])),
      ])),
  ]
}

/// `GET message/:guid`.
package enum MessageFindInput {
  package static let guid = InputField.string("guid", in: .path).rules(.required, .string)
  package static let with = RelationListInput.with(
    "`chat`/`chats`, `attachment`/`attachments`, `handle`, `attributedBody`, "
      + "`messageSummaryInfo`, `payloadData`, `appPayload` (an iMessage-app balloon's "
      + "payload, decoded)")

  package static let input = RouteInput(Self.self, validates: .path, [guid, with])
}

/// The five filters every `/message/count*` route accepts, as one identical list, documented
/// once. Each route adopts them with its own rules: `after` is required on `count/updated`
/// alone, and `count/me` is validated by nothing.
///
/// Each route still names all five as its own `static let`s, because the parity suites find
/// a field's read by the route's qualified name (`MessageCountUpdatedInput.after`), so a read
/// on one count cannot answer for another that forgot it.
package enum MessageCountFields {
  package static let chatGuid = InputField.string("chatGuid", in: .query)
    .described("Count only within this conversation.")
  package static let after = InputField.date("after", in: .query)
    .described("Only rows after this instant, in epoch MILLISECONDS.")
  package static let before = InputField.date("before", in: .query)
    .described("Only rows before this instant, in epoch MILLISECONDS.")
  package static let minRowId = InputField.integer("minRowId", .parseInt, in: .query)
    .described("Only messages with a ROWID at or above this.")
  package static let maxRowId = InputField.integer("maxRowId", .parseInt, in: .query)
    .described("Only messages with a ROWID at or below this.")
}

/// `GET message/count`.
package enum MessageCountInput {
  package static let chatGuid = MessageCountFields.chatGuid.rules(.string)
  package static let after = MessageCountFields.after.rules(.numeric, .min(0))
  package static let before = MessageCountFields.before.rules(.numeric, .min(1))
  package static let minRowId = MessageCountFields.minRowId.rules(.numeric, .min(0))
  package static let maxRowId = MessageCountFields.maxRowId.rules(.numeric, .min(1))

  package static let input = RouteInput(
    Self.self, validates: .query, [chatGuid, after, before, minRowId, maxRowId])
}

/// `GET message/count/updated`: the one count whose `after` is required, which a recorded
/// 400 (`get_api_v1_message_count_updated-5baa61-400.json`) holds.
package enum MessageCountUpdatedInput {
  package static let chatGuid = MessageCountFields.chatGuid.rules(.string)
  package static let after = MessageCountFields.after.rules(.required, .numeric, .min(0))
  package static let before = MessageCountFields.before.rules(.numeric, .min(1))
  package static let minRowId = MessageCountFields.minRowId.rules(.numeric, .min(0))
  package static let maxRowId = MessageCountFields.maxRowId.rules(.numeric, .min(1))

  package static let input = RouteInput(
    Self.self, validates: .query, [chatGuid, after, before, minRowId, maxRowId])
}

/// `GET message/count/me`, which the reference validates with nothing.
package enum MessageSentCountInput {
  package static let chatGuid = MessageCountFields.chatGuid
  package static let after = MessageCountFields.after
  package static let before = MessageCountFields.before
  package static let minRowId = MessageCountFields.minRowId
  package static let maxRowId = MessageCountFields.maxRowId

  package static let input = RouteInput(
    Self.self, [after, before, chatGuid, minRowId, maxRowId])
}
