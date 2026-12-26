//  QueryParseTableTests
//  Every way a request body becomes a message or chat query, as a table.
//
//  The layers on either side of `parse` are covered hard, and a mistake in the translation
//  between them changes what every client receives while all of those stay green: a relation
//  that loads the wrong column, a default that moved, a `sort` read the wrong way round. The
//  suites beside this one each pin a case that once broke (`PagingBoundsTests`,
//  `ChatQueryParticipantsTests`, `MessageQueryMappingTests`, `DateFieldParsingTests`); this
//  one pins the rest, so the next change to `parse` is a diff in a table.
//
//  `sort` casing is pinned here although HTTP never reaches it: both routes' validators refuse
//  anything but the exact spellings, as the reference's do. What `parse` does with another
//  casing is what a caller behind no validator gets.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBIMessage
import BBIMessageModel
import BBInterfaces
import BBSerialization
import Foundation
import Testing

@Suite("Query parse table")
struct QueryParseTableTests {

  private static func body(_ json: String) throws -> JSONValue {
    try JSONValue.parse(Data(json.utf8))
  }

  // MARK: - /message/query

  private static func message(_ json: String) throws -> MessageReader.Query {
    try MessageReader.Query.parse(try body(json))
  }

  /// The relation flags a query has set, by the name a client would read them under.
  private static func relationFlags(_ query: MessageReader.Query) -> Set<String> {
    let flags: [(String, Bool)] = [
      ("chats", query.withChats),
      ("attachments", query.withAttachments),
      ("chatParticipants", query.withChatParticipants),
      ("attributedBody", query.withAttributedBody),
      ("messageSummaryInfo", query.withMessageSummaryInfo),
      ("payloadData", query.withPayloadData),
      ("appPayload", query.withAppPayload),
      ("attachmentMetadata", query.withAttachmentMetadata),
    ]
    return Set(flags.filter(\.1).map(\.0))
  }

  @Test("An empty body is every default")
  func messageDefaults() throws {
    let query = try Self.message("{}")
    #expect(query.chatGUID == nil)
    #expect(query.limit == 100)
    #expect(query.offset == 0)
    #expect(!query.ascending, "newest first")
    #expect(query.after == nil)
    #expect(query.before == nil)
    #expect(query.dateField == .created)
    #expect(query.withHandle, "the handle is always joined, as the reference joins it")
    #expect(Self.relationFlags(query).isEmpty)
    #expect(query.filters.isEmpty)
    #expect(query.convertAttachments)
  }

  static let messageRelations: [(name: String, sets: Set<String>)] = [
    ("chat", ["chats"]),
    ("chats", ["chats"]),
    ("attachment", ["attachments"]),
    ("attachments", ["attachments"]),
    // Substring matching, which `RequestedRelations` explains: each reads as `chats` too.
    ("chat.participants", ["chats", "chatParticipants"]),
    ("attachment.metadata", ["attachments", "attachmentMetadata"]),
    ("attachments.metadata", ["attachments", "attachmentMetadata"]),
    ("attributedBody", ["attributedBody"]),
    ("attributed-body", ["attributedBody"]),
    ("message.attributedBody", ["attributedBody"]),
    ("messageSummaryInfo", ["messageSummaryInfo"]),
    ("message-summary-info", ["messageSummaryInfo"]),
    ("payloadData", ["payloadData"]),
    ("payload-data", ["payloadData"]),
    ("appPayload", ["appPayload"]),
    ("app-payload", ["appPayload"]),
    // Names this route does not read load nothing, and refuse nothing.
    ("handle", []),
    ("lastmessage", []),
    ("unknown-relation", []),
  ]

  @Test("Each relation name sets its flags and no others", arguments: messageRelations)
  func messageRelation(_ row: (name: String, sets: Set<String>)) throws {
    let query = try Self.message(#"{"with": ["\#(row.name)"]}"#)
    #expect(Self.relationFlags(query) == row.sets)
    // Casing and surrounding space are the client's, and read the same.
    let shouted = try Self.message(#"{"with": ["  \#(row.name.uppercased()) "]}"#)
    #expect(Self.relationFlags(shouted) == row.sets)
  }

  @Test("`with` as one comma-separated string reads as the array would")
  func messageRelationString() throws {
    let query = try Self.message(#"{"with": "chat, attachment"}"#)
    #expect(Self.relationFlags(query) == ["chats", "attachments"])
  }

  @Test("`with` that is neither an array nor a string loads nothing")
  func messageRelationOtherShape() throws {
    #expect(Self.relationFlags(try Self.message(#"{"with": 7}"#)).isEmpty)
    #expect(Self.relationFlags(try Self.message(#"{"with": null}"#)).isEmpty)
  }

  /// The reference answers `""` with a 500. This server answers it newest-first, the default,
  /// which is what a client that sent nothing gets from both.
  static let messageSorts: [(sort: String?, ascending: Bool)] = [
    (nil, false),
    ("DESC", false),
    ("ASC", true),
    ("asc", true),
    ("Asc", true),
    ("desc", false),
    ("", false),
    ("sideways", false),
  ]

  @Test("`sort` is ascending only for ASC, in any casing", arguments: messageSorts)
  func messageSort(_ row: (sort: String?, ascending: Bool)) throws {
    let json = row.sort.map { #"{"sort": "\#($0)"}"# } ?? "{}"
    #expect(try Self.message(json).ascending == row.ascending)
  }

  @Test("Every other field is read from its own key")
  func messageFields() throws {
    let query = try Self.message(
      #"""
      {"chatGuid": "iMessage;-;+12025550143", "limit": "25", "offset": 10,
       "after": 1700000000000, "before": 1800000000000,
       "convertAttachments": false}
      """#)
    #expect(query.chatGUID == "iMessage;-;+12025550143")
    #expect(query.limit == 25, "a numeric string is read as the reference reads it")
    #expect(query.offset == 10)
    #expect(query.after == Date(timeIntervalSince1970: 1_700_000_000))
    #expect(query.before == Date(timeIntervalSince1970: 1_800_000_000))
    #expect(!query.convertAttachments)
  }

  // MARK: - /chat/query

  private static func chat(_ json: String) throws -> ChatInterface.Query {
    try ChatInterface.Query.parse(try body(json))
  }

  @Test("An empty chat body is every default")
  func chatDefaults() throws {
    let query = try Self.chat("{}")
    #expect(query.guid == nil)
    #expect(query.limit == 1000)
    #expect(query.offset == 0)
    #expect(query.archived == .included)
    #expect(query.withParticipants)
    #expect(!query.withLastMessage)
    #expect(query.order == .byRowID)
  }

  @Test("An empty guid is no filter, and includeArchived false leaves archived chats out")
  func chatFields() throws {
    #expect(try Self.chat(#"{"guid": ""}"#).guid == nil)
    #expect(try Self.chat(#"{"guid": "iMessage;-;+12025550143"}"#).guid != nil)
    #expect(try Self.chat(#"{"includeArchived": false}"#).archived == .excluded)
    #expect(try Self.chat(#"{"includeArchived": true}"#).archived == .included)
    let paged = try Self.chat(#"{"limit": "50", "offset": "100"}"#)
    #expect(paged.limit == 50)
    #expect(paged.offset == 100)
  }

  /// Matched EXACTLY, the reference's `arrayHasOne`, unlike the message relations.
  static let chatRelations: [(name: String, loadsLastMessage: Bool)] = [
    ("lastmessage", true),
    ("last-message", true),
    ("lastMessage", true),
    ("LAST-MESSAGE", true),
    ("last_message", false),
    ("lastmessages", false),
    ("message", false),
    ("participants", false),
  ]

  @Test("Only the two spellings of the last message load it", arguments: chatRelations)
  func chatRelation(_ row: (name: String, loadsLastMessage: Bool)) throws {
    #expect(try Self.chat(#"{"with": ["\#(row.name)"]}"#).withLastMessage == row.loadsLastMessage)
  }

  /// `(with, sort) -> order`. The reference forces the last-message sort when the relation is
  /// asked for and `sort` is EMPTY, `""` included, which it lets through its validator as
  /// falsy; measured, `{"with": ["lastmessage"], "sort": ""}` comes back reordered there.
  ///
  /// `{"sort": "lastmessage"}` with no relation is a KNOWN DIFFERENCE, and a decided one: the
  /// reference sorts only when the last message was loaded and answers that request in ROWID
  /// order, and this server orders it by last message. See `decisions/compatibility.md`,
  /// "The chat list is sorted before it is paged, unlike the reference's".
  static let chatOrders: [(with: [String], sort: String?, order: ChatOrder)] = [
    ([], nil, .byRowID),
    ([], "", .byRowID),
    (["lastmessage"], nil, .byLastMessage),
    (["lastmessage"], "", .byLastMessage),
    (["lastmessage"], "lastmessage", .byLastMessage),
    (["last-message"], nil, .byLastMessage),
    (["lastmessage"], "LastMessage", .byLastMessage),
    (["lastmessage"], "rowid", .byRowID),
    ([], "lastmessage", .byLastMessage),
  ]

  @Test("The order follows `with` and `sort` together", arguments: chatOrders)
  func chatOrder(_ row: (with: [String], sort: String?, order: ChatOrder)) throws {
    let with = row.with.map { #""\#($0)""# }.joined(separator: ", ")
    let sort = row.sort.map { #", "sort": "\#($0)""# } ?? ""
    #expect(try Self.chat(#"{"with": [\#(with)]\#(sort)}"#).order == row.order)
  }
}
