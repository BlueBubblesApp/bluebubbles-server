//  InterfaceDataSourceTests
//  The read tools over the real interfaces, against Apple's schema.
//
//  The scripted source proves the tools' own rules. This proves the adapter: that a chat
//  identifier is resolved the way every other caller's is, that the anchored cursor pages a
//  real `message` table without losing or repeating a row, that a reaction and an
//  attachment come out as what a tool may say about them, and that no file name does.
//
//  Asserted against the committed Sonoma fixture: a direct chat with four messages a minute
//  apart from 2024-06-01T12:00:00Z (one carrying an image, one a reaction), a group named
//  "Weekend Plans" with three, and an SMS chat with none.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBContacts
import BBCore
import BBIMessage
import BBInterfaces
import BBMCP
import BBPersistence
import BBSerialization
import BBTestSupport
import Foundation
import GRDB
import Testing

@Suite("MCP read tools over the interfaces", .removingChatDBCopies)
struct InterfaceDataSourceTests {

  private static let direct = "iMessage;-;+12025550143"
  private static let group = "iMessage;+;chat000000000000000001"

  private struct Fixture {
    let endpoint: MCPEndpoint
    let contact: ContactInterface

    func call(_ tool: String, _ arguments: [String: JSONValue] = [:]) async -> MCPReply {
      let body = MCPHarness.body(
        .object([
          "jsonrpc": .string("2.0"), "id": .int(1), "method": .string("tools/call"),
          "params": .object(["name": .string(tool), "arguments": .object(arguments)]),
        ]))
      return MCPReply(
        response: await endpoint.handle(
          MCPHTTPRequest(method: "POST", headers: [:], body: body), caller: MCPHarness.caller()))
    }
  }

  /// - Parameter texts: message text to write into the copy before it is opened, by GUID.
  private func fixture(
    contactsEnabled: Bool = true, texts: [String: String] = [:]
  ) async throws -> Fixture {
    let path = try CommittedChatDB.copy()
    if !texts.isEmpty {
      let writer = try DatabaseQueue(path: path.path)
      try await writer.write { db in
        for (guid, text) in texts {
          try db.execute(
            sql: "UPDATE message SET text = ? WHERE guid = ?", arguments: [text, guid])
        }
      }
      try writer.close()
    }
    let database = try ReadOnlyDatabase(path: path.path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 14)
    let repository = ChatDatabase(database: database, profile: profile)
    let serializer = MessageSerializer()

    let appDatabase = try AppDatabase.inMemory(contributors: [ContactsSchema.self])
    let contact = ContactInterface(
      index: ContactIndex(database: appDatabase),
      // Beside the copy, so nothing is written to the real application support directory.
      avatars: ContactAvatarStore(
        directory: path.deletingLastPathComponent().appendingPathComponent("avatars")),
      isEnabled: { contactsEnabled })

    let interfaces = ServerInterfaces(
      message: MessageInterfaces(
        chatDatabase: repository, serializer: serializer,
        appleScript: InterfaceFixtures.noSender),
      chat: ChatInterface(
        chatDatabase: repository, serializer: serializer,
        appleScript: InterfaceFixtures.noSender),
      handle: HandleInterface(chatDatabase: repository),
      attachment: AttachmentInterface(chatDatabase: repository))
    let data = InterfaceDataSource(
      interfaces: { interfaces },
      contacts: contact,
      status: {
        MCPServerStatus(
          serverVersion: "9.9.9", macOSVersion: "14.6.1", searchIndexReady: false,
          reactionsAvailable: false)
      })
    return Fixture(endpoint: MCPEndpoint(data: data), contact: contact)
  }

  private func ids(_ reply: MCPReply) -> [String] {
    reply.structured?["messages"]?.arrayValue?.compactMap { $0["message_id"]?.stringValue } ?? []
  }

  private static func message(_ number: Int) -> String {
    "11111111-0000-0000-0000-00000000000\(number)"
  }

  // MARK: - Chats

  @Test("Chats come newest first, with the group's name and each chat's newest message")
  func chats() async throws {
    let fixture = try await fixture()
    let reply = await fixture.call("list_chats")
    let chats = try #require(reply.structured?["chats"]?.arrayValue)
    #expect(chats.count == 3)
    let group = try #require(chats.first)
    #expect(group["name"] == .string("Weekend Plans"))
    #expect(group["is_group"] == .bool(true))
    #expect(group["service"] == .string("iMessage"))
    #expect(group["last_message_preview"] == .string("Actually, make it Sunday"))
    #expect(group["last_message_at"] == .string("2024-06-01T12:06:00.000Z"))
    #expect(MCPSchemaCheck.problems(reply.structured, against: MCPReadTools.listChats).isEmpty)
  }

  @Test("A participant carries the address book's name once the contact exists")
  func participantNames() async throws {
    let fixture = try await fixture()
    _ = try await fixture.contact.writer.create(
      ContactInterface.ContactDraft(
        firstName: "Alex", lastName: "Example", phoneNumbers: ["+12025550143"]))
    let reply = await fixture.call("list_chats")
    let participants =
      reply.structured?["chats"]?.arrayValue?
      .flatMap { $0["participants"]?.arrayValue ?? [] } ?? []
    let named = participants.first { $0["address"] == .string("+12025550143") }
    #expect(named?["name"] == .string("Alex Example"))
  }

  @Test("With Contacts off, chats and messages are still served, by address")
  func namesAreOptional() async throws {
    let fixture = try await fixture(contactsEnabled: false)
    let chats = await fixture.call("list_chats")
    #expect(!chats.isToolError)
    #expect(chats.structured?["chats"]?.arrayValue?.count == 3)
    let messages = await fixture.call("get_chat_messages", ["chat_id": .string(Self.direct)])
    #expect(!messages.isToolError)
    #expect(messages.structured?["messages"]?[1]?["from"]?["name"] == .null)

    let lookup = await fixture.call("find_contact", ["query": .string("Alex")])
    #expect(lookup.isToolError)
    #expect(lookup.text?.contains("Contacts integration is switched off") == true)
  }

  // MARK: - Messages

  @Test("A chat's messages come newest first, as who, when and what")
  func messages() async throws {
    let fixture = try await fixture()
    let reply = await fixture.call("get_chat_messages", ["chat_id": .string(Self.direct)])
    #expect(ids(reply) == [5, 3, 2, 1].map(Self.message))

    let messages = try #require(reply.structured?["messages"]?.arrayValue)
    let reaction = messages[0]
    #expect(reaction["reaction_to"] == .string(Self.message(2)))

    let photo = messages[1]
    #expect(photo["text"] == .string("Sending a photo"))
    #expect(photo["is_from_me"] == .bool(false))
    #expect(photo["from"]?["address"] == .string("+12025550143"))
    #expect(photo["sent_at"] == .string("2024-06-01T12:02:00.000Z"))
    #expect(
      photo["attachments"] == .array([.object(["kind": .string("image"), "count": .int64(1)])]))

    let mine = messages[2]
    #expect(mine["is_from_me"] == .bool(true))
    #expect(mine["from"] == .null)
    #expect(mine["attachments"] == .array([]))
    #expect(
      MCPSchemaCheck.problems(reply.structured, against: MCPReadTools.getChatMessages).isEmpty)
  }

  @Test("No attachment name, path or type string reaches a result")
  func noAttachmentNames() async throws {
    let fixture = try await fixture()
    let reply = await fixture.call("get_chat_messages", ["chat_id": .string(Self.direct)])
    let body = String(decoding: reply.response.body, as: UTF8.self).lowercased()
    #expect(body.contains("sending a photo"), "the read did not return the message at all")
    for leaked in ["photo.heic", ".heic", "image/heic", "22222222-0000", "attachments/"] {
      #expect(!body.contains(leaked), "\(leaked) reached the result")
    }
  }

  @Test("The cursor pages a real conversation to its end without losing or repeating a row")
  func paging() async throws {
    let fixture = try await fixture()
    let first = await fixture.call(
      "get_chat_messages", ["chat_id": .string(Self.direct), "limit": .int(2)])
    #expect(ids(first) == [5, 3].map(Self.message))
    let cursor = try #require(first.structured?["next_cursor"]?.stringValue)

    let second = await fixture.call(
      "get_chat_messages",
      ["chat_id": .string(Self.direct), "limit": .int(2), "before": .string(cursor)])
    #expect(ids(second) == [2, 1].map(Self.message))
    #expect(second.structured?["next_cursor"] == .null)
  }

  @Test("A chat identifier is resolved, not compared: the `any` spelling names the same chat")
  func identifierIsResolved() async throws {
    let fixture = try await fixture()
    let any = await fixture.call("get_chat_messages", ["chat_id": .string("any;-;+12025550143")])
    #expect(ids(any) == [5, 3, 2, 1].map(Self.message))
  }

  @Test("An unknown chat is a refusal, not an empty conversation")
  func unknownChat() async throws {
    let fixture = try await fixture()
    let reply = await fixture.call(
      "get_chat_messages", ["chat_id": .string("iMessage;-;nobody@example.com")])
    #expect(reply.isToolError)
    #expect(reply.text?.contains("no chat with that chat_id") == true)
  }

  // MARK: - Search

  @Test("A search finds text in any chat, says which chat, and leaves reactions out")
  func search() async throws {
    let fixture = try await fixture()
    let reply = await fixture.call("search_messages", ["query": .string("saturday")])
    #expect(ids(reply) == [Self.message(4)])
    let hit = try #require(reply.structured?["messages"]?[0])
    #expect(hit["text"] == .string("Are we still on for Saturday?"))
    let chat = try #require(hit["chat_id"]?.stringValue)
    #expect(ChatGUID.sameChat(chat, Self.group))
    // The fixture's server has no index, and the result says so.
    #expect(reply.structured?["search_is_complete"] == .bool(false))
    #expect(MCPSchemaCheck.problems(reply.structured, against: MCPReadTools.searchMessages).isEmpty)
  }

  @Test("A search scoped to a chat stays in it, and an unknown chat is refused")
  func scopedSearch() async throws {
    let fixture = try await fixture()
    let elsewhere = await fixture.call(
      "search_messages", ["query": .string("saturday"), "chat_id": .string(Self.direct)])
    #expect(!elsewhere.isToolError)
    #expect(ids(elsewhere).isEmpty)

    let inside = await fixture.call(
      "search_messages", ["query": .string("saturday"), "chat_id": .string(Self.group)])
    #expect(ids(inside) == [Self.message(4)])

    let unknown = await fixture.call(
      "search_messages",
      ["query": .string("saturday"), "chat_id": .string("iMessage;-;nobody@example.com")])
    #expect(unknown.isToolError)
  }

  @Test("A search is literal: `%` and `_` in the query are characters, not wildcards")
  func searchIsLiteral() async throws {
    // Message 6 is rewritten to carry a real per cent sign; message 4 says "Saturday" and
    // message 7 "Sunday". As a pattern, `%day` would find both of those and `S_nday` the
    // second, and `100%` would also match a "1000".
    let fixture = try await fixture(texts: [
      Self.message(6): "Yes, 100% see you then", Self.message(3): "Sending 1000 photos",
    ])
    let percent = await fixture.call("search_messages", ["query": .string("100%")])
    #expect(ids(percent) == [Self.message(6)])

    for wildcard in ["%day", "S_nday", "on_for"] {
      let reply = await fixture.call("search_messages", ["query": .string(wildcard)])
      #expect(!reply.isToolError, "\(wildcard)")
      #expect(ids(reply).isEmpty, "`\(wildcard)` was read as a pattern")
    }
  }

  // MARK: - Contacts

  @Test("A contact is found by name and returned as a name and its addresses")
  func findContact() async throws {
    let fixture = try await fixture()
    _ = try await fixture.contact.writer.create(
      ContactInterface.ContactDraft(
        firstName: "Alex", lastName: "Example", birthday: "1990-01-01",
        phoneNumbers: ["+12025550143"], emailAddresses: ["someone@example.com"]))
    let reply = await fixture.call("find_contact", ["query": .string("Alex")])
    let contacts = try #require(reply.structured?["contacts"]?.arrayValue)
    #expect(contacts.count == 1)
    #expect(contacts[0]["name"] == .string("Alex Example"))
    #expect(
      contacts[0]["addresses"] == .array([.string("+12025550143"), .string("someone@example.com")]))
    #expect(contacts[0].objectKeys == ["name", "addresses"])
    #expect(!String(decoding: reply.response.body, as: UTF8.self).contains("1990"))
  }

  @Test("Every tool names a contact by the one rule, ContactInterface.displayName(for:)")
  func contactNamesAgreeAcrossTools() async throws {
    // A record with a family name alone: the rule (a v1 wire value) gives it no name. It
    // is still found by that name, and it is null in all three places rather than "Example"
    // in one and absent in the others.
    let fixture = try await fixture()
    let record = try await fixture.contact.writer.create(
      ContactInterface.ContactDraft(lastName: "Example", phoneNumbers: ["+12025550143"]))
    #expect(ContactInterface.displayName(for: record) == nil)

    let lookup = await fixture.call("find_contact", ["query": .string("Example")])
    let contacts = try #require(lookup.structured?["contacts"]?.arrayValue)
    #expect(contacts.count == 1, "a family-name-only contact must stay findable")
    #expect(contacts.first?["name"] == .null)
    #expect(contacts.first?["addresses"] == .array([.string("+12025550143")]))
    #expect(MCPSchemaCheck.problems(lookup.structured, against: MCPReadTools.findContact).isEmpty)

    let chats = await fixture.call("list_chats")
    let participant = chats.structured?["chats"]?.arrayValue?
      .flatMap { $0["participants"]?.arrayValue ?? [] }
      .first { $0["address"] == .string("+12025550143") }
    #expect(participant?["name"] == .null)

    let messages = await fixture.call("get_chat_messages", ["chat_id": .string(Self.direct)])
    #expect(messages.structured?["messages"]?[1]?["from"]?["name"] == .null)
  }

  @Test("A contact with a given name is named alike by every tool")
  func givenNameAgreesAcrossTools() async throws {
    let fixture = try await fixture()
    let record = try await fixture.contact.writer.create(
      ContactInterface.ContactDraft(firstName: "Alex", phoneNumbers: ["+12025550143"]))
    let expected = try #require(ContactInterface.displayName(for: record))

    let lookup = await fixture.call("find_contact", ["query": .string("Alex")])
    #expect(lookup.structured?["contacts"]?[0]?["name"] == .string(expected))
    let messages = await fixture.call("get_chat_messages", ["chat_id": .string(Self.direct)])
    #expect(messages.structured?["messages"]?[1]?["from"]?["name"] == .string(expected))
  }

  // MARK: - No database

  /// A contact interface over an index of its own, with pictures kept in a temporary
  /// directory so nothing is written to the real application support directory.
  private static func contactsWithoutMessages() throws -> ContactInterface {
    ContactInterface(
      index: ContactIndex(
        database: try AppDatabase.inMemory(contributors: [ContactsSchema.self])),
      avatars: ContactAvatarStore(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(
          "bb-mcp-contacts-\(UUID().uuidString)", isDirectory: true)))
  }

  private static func endpointWithoutMessages(contacts: ContactInterface) -> MCPEndpoint {
    MCPEndpoint(
      data: InterfaceDataSource(
        interfaces: { nil },
        contacts: contacts,
        status: {
          MCPServerStatus(
            serverVersion: "9.9.9", macOSVersion: "14.6.1", searchIndexReady: false,
            reactionsAvailable: false)
        }))
  }

  private static func call(
    _ tool: String, _ arguments: [String: JSONValue], on endpoint: MCPEndpoint
  ) async -> MCPReply {
    let body = MCPHarness.body(
      .object([
        "jsonrpc": .string("2.0"), "id": .int(1), "method": .string("tools/call"),
        "params": .object(["name": .string(tool), "arguments": .object(arguments)]),
      ]))
    return MCPReply(
      response: await endpoint.handle(
        MCPHTTPRequest(method: "POST", headers: [:], body: body), caller: MCPHarness.caller()))
  }

  @Test("With no readable message database, every message read says so")
  func unavailable() async throws {
    let endpoint = Self.endpointWithoutMessages(contacts: try Self.contactsWithoutMessages())
    let calls: [(String, [String: JSONValue])] = [
      ("list_chats", [:]),
      ("get_chat_messages", ["chat_id": .string(Self.direct)]),
      ("search_messages", ["query": .string("saturday")]),
    ]
    for (tool, arguments) in calls {
      let reply = await Self.call(tool, arguments, on: endpoint)
      #expect(reply.isToolError, "\(tool)")
      #expect(reply.text?.contains("cannot read the Messages database") == true, "\(tool)")
    }
  }

  /// Contacts live in `app.db` and the address book, so the one tool whose content is the
  /// contacts answers on a server that cannot read chat.db at all.
  @Test("find_contact answers with no readable message database")
  func findContactNeedsNoMessageDatabase() async throws {
    let contacts = try Self.contactsWithoutMessages()
    _ = try await contacts.writer.create(
      ContactInterface.ContactDraft(
        firstName: "Alex", lastName: "Example", phoneNumbers: ["+12025550143"]))
    let endpoint = Self.endpointWithoutMessages(contacts: contacts)

    let reply = await Self.call("find_contact", ["query": .string("Alex")], on: endpoint)
    #expect(!reply.isToolError)
    #expect(reply.structured?["contacts"]?[0]?["name"] == .string("Alex Example"))
  }
}
