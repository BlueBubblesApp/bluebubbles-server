//  MessageQueryMappingTests
//  `/message/query` and `/message/:guid` read `with` through one mapping, and the listing's
//  unknown-chat answer is the reader's, callable without HTTP.
//
//  The two routes spelled the relation flags out separately, and two spellings of one rule
//  drift: the lookup once read three relations and defaulted the rest. Both now go through
//  `MessageReader.Query.load(_:)`, and this holds them to the same answer for every relation
//  a client can name, with the one flag the lookup does not read (`attachment.metadata`)
//  asserted as a difference rather than left to chance.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBIMessage
import BBIMessageModel
import BBInterfaces
import BBPersistence
import BBSerialization
import BBTestSupport
import Foundation
import Testing

@Suite("Message query mapping", .removingChatDBCopies)
struct MessageQueryMappingTests {

  /// Every flag `load(_:)` sets, by name, so a mismatch says which.
  private static func relationFlags(_ query: MessageReader.Query) -> [String: Bool] {
    [
      "chats": query.withChats, "attachments": query.withAttachments,
      "handle": query.withHandle, "chatParticipants": query.withChatParticipants,
      "attributedBody": query.withAttributedBody,
      "messageSummaryInfo": query.withMessageSummaryInfo,
      "payloadData": query.withPayloadData, "appPayload": query.withAppPayload,
    ]
  }

  /// Each spelling a client sends, alone and all together, plus nothing at all.
  private static let relationLists: [[String]] = [
    [], ["chat"], ["chats"], ["attachment"], ["attachments"], ["handle"],
    ["chat.participants"], ["attributedBody"], ["attributed-body"], ["messageSummaryInfo"],
    ["message-summary-info"], ["payloadData"], ["payload-data"], ["appPayload"],
    ["app-payload"], ["attachment.metadata"],
    [
      "chats", "attachments", "chat.participants", "attributedBody", "messageSummaryInfo",
      "payloadData", "appPayload",
    ],
  ]

  @Test("`find` and `query` map every relation identically", arguments: relationLists)
  func findAndQueryAgree(_ relations: [String]) throws {
    let listing = try MessageReader.Query.parse(
      .object(["with": .array(relations.map(JSONValue.string))]))
    let lookup = MessageReader.Query(
      find: RequestedRelations(commaSeparated: relations.joined(separator: ",")))

    #expect(Self.relationFlags(lookup) == Self.relationFlags(listing))
  }

  @Test("The lookup leaves `attachment.metadata` to the listing")
  func lookupDoesNotLoadAttachmentMetadata() throws {
    let listing = try MessageReader.Query.parse(
      .object(["with": .array([.string("attachment.metadata")])]))
    let lookup = MessageReader.Query(find: RequestedRelations(["attachment.metadata"]))

    #expect(listing.withAttachmentMetadata)
    #expect(!lookup.withAttachmentMetadata)
  }

  @Test("A `where` the server cannot apply is a 400 carrying the statement's sentence")
  func unsupportedFilterIsAnInvalidRequest() throws {
    let body = RequestValues(
      .object(["where": .array([.object(["statement": .string("no such statement")])])]))
    let error = #expect(throws: InterfaceError.self) {
      _ = try MessageReader.Query(v1: body)
    }
    #expect(
      error
        == .invalidRequest(
          MessageFilter.Unsupported(statement: "no such statement").body))
  }

  // MARK: - The listing

  private func reader() async throws -> MessageReader {
    let path = try CommittedChatDB.copy()
    let database = try ReadOnlyDatabase(path: path.path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 14)
    return MessageReader(
      chatDatabase: ChatDatabase(database: database, profile: profile),
      serializer: MessageSerializer())
  }

  @Test("A chat that does not exist is answered before any query")
  func unknownChatIsReported() async throws {
    let guid = "any;-;chat000000000000000099"
    let listing = try await reader().listing(MessageReader.Query(chatGUID: guid, limit: 10))
    guard case .unknownChat(let reported) = listing else {
      Issue.record("expected the unknown-chat answer, got \(listing)")
      return
    }
    #expect(reported == guid)
    #expect(MessageReader.unknownChatSentence(guid) == "No chat found with GUID: \(guid)")
  }

  @Test("A known chat, under any prefix, is a page with the query's own total")
  func knownChatIsAPage() async throws {
    let reader = try await reader()
    // The fixture stores `iMessage;`; `any;` is what macOS 26 writes, and it is the same chat.
    for guid in ["iMessage;-;+12025550143", "any;-;+12025550143"] {
      let query = MessageReader.Query(chatGUID: guid, limit: 10)
      guard case .page(let rows, let total) = try await reader.listing(query) else {
        Issue.record("\(guid) was reported missing")
        continue
      }
      #expect(total == (try await reader.total(query)))
      #expect(rows.count <= total)
    }
  }
}
