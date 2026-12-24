//  InterfaceDataSourceTests
//  The read tools over the real interfaces, against Apple's schema.
//
//  The scripted source proves the tools' own rules. This proves the adapter: that a chat
//  identifier is resolved the way every other caller's is, that the anchored cursor pages a
//  real `message` table without losing or repeating a row, that a reaction and an
//  attachment come out as what a tool may say about them, that no path does, and that
//  `get_attachment` reads only a file chat.db names for an attachment a chat shows.
//
//  Asserted against the committed Sonoma fixture: a direct chat with four messages a minute
//  apart from 2024-06-01T12:00:00Z (one carrying an image, one a reaction), a group named
//  "Weekend Plans" with three (one a reply to another), and an SMS chat with none. Every
//  incoming message is read. The image's row names a file that is not on any Mac, so a test
//  that needs the file points the row at one it generated beside the copy.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBContacts
import BBCore
import BBIMessage
import BBInterfaces
import BBMCP
import BBMedia
import BBPersistence
import BBPrivateAPIContract
import BBSerialization
import BBTestSupport
import CoreGraphics
import Foundation
import GRDB
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite("MCP read tools over the interfaces", .removingChatDBCopies)
struct InterfaceDataSourceTests {

  private static let direct = "iMessage;-;+12025550143"
  private static let group = "iMessage;+;chat000000000000000001"

  private struct Fixture {
    let endpoint: MCPEndpoint
    let data: InterfaceDataSource
    let contact: ContactInterface

    /// The copy's own directory, for a file a test generates.
    let directory: URL

    func call(
      _ tool: String, _ arguments: [String: JSONValue] = [:],
      caller: MCPCaller = MCPHarness.caller()
    ) async -> MCPReply {
      let body = MCPHarness.body(
        .object([
          "jsonrpc": .string("2.0"), "id": .int(1), "method": .string("tools/call"),
          "params": .object(["name": .string(tool), "arguments": .object(arguments)]),
        ]))
      return MCPReply(
        response: await endpoint.handle(
          MCPHTTPRequest(method: "POST", headers: [:], body: body), caller: caller))
    }
  }

  /// - Parameters:
  ///   - texts: message text to write into the copy before it is opened, by GUID.
  ///   - unread: messages to mark unread in the copy, as Messages marks them.
  ///   - edit: anything else to change in the copy, given its directory.
  private func fixture(
    contactsEnabled: Bool = true, texts: [String: String] = [:], unread: [String] = [],
    edit: (@Sendable (Database, URL) throws -> Void)? = nil
  ) async throws -> Fixture {
    let path = try CommittedChatDB.copy()
    let directory = path.deletingLastPathComponent()
    if !texts.isEmpty || !unread.isEmpty || edit != nil {
      let writer = try DatabaseQueue(path: path.path)
      try await writer.write { db in
        try edit?(db, directory)
        for (guid, text) in texts {
          try db.execute(
            sql: "UPDATE message SET text = ? WHERE guid = ?", arguments: [text, guid])
        }
        for guid in unread {
          try db.execute(sql: "UPDATE message SET is_read = 0 WHERE guid = ?", arguments: [guid])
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
        subscription: .unenforced, chatDatabase: repository, serializer: serializer,
        staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender),
      chat: ChatInterface(
        subscription: .unenforced, chatDatabase: repository, serializer: serializer,
        appleScript: InterfaceFixtures.noSender),
      handle: HandleInterface(chatDatabase: repository),
      attachment: AttachmentInterface(chatDatabase: repository))
    let data = InterfaceDataSource(
      interfaces: { interfaces },
      contacts: contact,
      status: {
        MCPServerStatus(
          serverVersion: "9.9.9", macOSVersion: "14.6.1", searchIndexReady: false,
          privateAPIConnected: false)
      },
      outgoing: OutgoingFiles(
        directory: directory.appendingPathComponent("outgoing"),
        uploads: UploadStore(directory: directory.appendingPathComponent("uploads"))))
    return Fixture(
      endpoint: MCPEndpoint(
        data: data,
        readableChats: { $0 == "limited" ? .chats([Self.direct]) : .unrestricted }),
      data: data, contact: contact, directory: directory)
  }

  private func ids(_ reply: MCPReply) -> [String] {
    reply.structured?["messages"]?.arrayValue?.compactMap { $0["message_id"]?.stringValue } ?? []
  }

  private static let attachment = "22222222-0000-0000-0000-000000000001"
  private static let viewer = MCPHarness.caller([.read, .attachments])

  private static func message(_ number: Int) -> String {
    "11111111-0000-0000-0000-00000000000\(number)"
  }

  // MARK: - A token kept to its chats

  private static let limited = MCPHarness.caller([.read, .attachments], id: "limited")

  @Test("A token kept to one chat reads nothing from any other, through any tool")
  func limitedReading() async throws {
    let fixture = try await fixture(texts: [Self.message(6): "Sending a photo to the group"])
    let chats = await fixture.call("list_chats", caller: Self.limited)
    #expect(chats.structured?["chats"]?.arrayValue?.map { $0["chat_id"] } == [.string(Self.direct)])

    let own = await fixture.call(
      "get_chat_messages", ["chat_id": .string(Self.direct)], caller: Self.limited)
    #expect(ids(own) == [5, 3, 2, 1].map(Self.message))
    for tool in ["get_chat_messages", "search_messages"] {
      let other = await fixture.call(
        tool,
        tool == "search_messages"
          ? ["chat_id": .string(Self.group), "query": .string("photo")]
          : ["chat_id": .string(Self.group)], caller: Self.limited)
      #expect(other.isToolError, "\(tool) read a chat the token may not")
      #expect(other.text?.contains("only the chats chosen for it") == true)
    }

    let everywhere = await fixture.call("search_messages", ["query": .string("photo")])
    #expect(ids(everywhere).contains(Self.message(6)), "the other chat's message is not a hit")
    let search = await fixture.call(
      "search_messages", ["query": .string("photo")], caller: Self.limited)
    #expect(ids(search) == [Self.message(3)])
    let recent = await fixture.call(
      "get_recent_messages", ["since": .string("2024-01-01T00:00:00Z")], caller: Self.limited)
    #expect(!ids(recent).isEmpty)
    #expect(Set(ids(recent)).isSubset(of: Set([1, 2, 3].map(Self.message))))
  }

  @Test("A token kept to a chat cannot see a photo that is only in another")
  func limitedAttachments() async throws {
    let fixture = try await fixture()
    let elsewhere = fixture.data.limited(to: .chats([Self.group]))
    let bounds = MCPImageBounds(maximumEdge: 100, byteLimit: 100_000)
    await #expect(throws: MCPDataError.unknownAttachment) {
      _ = try await elsewhere.attachmentImage(id: Self.attachment, bounds: bounds)
    }
    // Its own chat's gets past the check, to a file this fixture does not have.
    let own = fixture.data.limited(to: .chats([Self.direct]))
    await #expect(throws: MCPDataError.attachmentNotOnThisMac) {
      _ = try await own.attachmentImage(id: Self.attachment, bounds: bounds)
    }
  }

  @Test("A list naming no chat reads nothing, and is not read as no list")
  func emptyLimit() async throws {
    let data = try await fixture().data.limited(to: .chats([]))
    #expect(try await data.chats(limit: 10, offset: 0).isEmpty)
    let recent = try await data.recentMessages(
      since: .distantPast, unreadOnly: false, before: nil, limit: 10, offset: 0)
    #expect(recent.isEmpty)
    #expect(try await data.messages(withIDs: [Self.message(1)]).isEmpty)
  }

  @Test("A text is an arrival; a group change and an empty row are not")
  func arrivals() async throws {
    let fixture = try await fixture(edit: { db, _ in
      try db.execute(
        sql: "UPDATE message SET item_type = 2 WHERE guid = ?", arguments: [Self.message(6)])
      try db.execute(
        sql: "UPDATE message SET text = NULL, attributedBody = NULL WHERE guid = ?",
        arguments: [Self.message(1)])
    })
    let photo = try #require(try await fixture.data.arrival(Self.message(3)))
    #expect(photo.hasAttachments)
    #expect(!photo.isFromMe && !photo.isWithSelf)
    #expect(photo.text == "Sending a photo")
    for quiet in [6, 1] {
      #expect(try await fixture.data.arrival(Self.message(quiet)) == nil, "message \(quiet)")
    }
    #expect(try await fixture.data.arrival("nothing") == nil)
  }

  @Test("A reaction arrives as one and reads with the message it is on, until it is taken back")
  func reactionArrivals() async throws {
    for (type, emoji, name, shown) in [
      (2001, nil, "like", "\u{1F44D}"), (2006, "\u{1F680}", "emoji", "\u{1F680}"),
    ] as [(Int, String?, String, String)] {
      let fixture = try await fixture(edit: { db, _ in
        // Emoji reactions came with macOS 15, and the fixture is Sonoma's.
        try db.execute(sql: "ALTER TABLE message ADD COLUMN associated_message_emoji TEXT")
        try db.execute(
          sql: """
            UPDATE message SET associated_message_type = ?, associated_message_emoji = ?
            WHERE guid = ?
            """, arguments: [type, emoji, Self.message(5)])
      })
      let arrival = try #require(try await fixture.data.arrival(Self.message(5)))
      #expect(arrival.kind == .reactionAdded)
      #expect(arrival.text == emoji ?? name)
      let read = try #require(try await fixture.data.reactions(withIDs: [Self.message(5)]).first)
      #expect(read.name == name && read.emoji == shown)
      #expect(read.target?.id == Self.message(2))
      #expect(read.target?.text?.isEmpty == false)
      let hidden = fixture.data.limited(to: .chats([Self.group]))
      #expect(try await hidden.reactions(withIDs: [Self.message(5)]).isEmpty)
    }
    for type in [3001, 4001, 2] {
      let fixture = try await fixture(edit: { db, _ in
        try db.execute(
          sql: "UPDATE message SET associated_message_type = ? WHERE guid = ?",
          arguments: [type, Self.message(5)])
      })
      #expect(try await fixture.data.arrival(Self.message(5)) == nil, "type \(type)")
      #expect(try await fixture.data.reactions(withIDs: [Self.message(5)]).isEmpty)
    }
  }

  @Test("A vote arrives as one, and one whose poll cannot be read holds nothing up")
  func voteArrivals() async throws {
    let fixture = try await fixture(edit: { db, _ in
      try db.execute(
        sql: "UPDATE message SET associated_message_type = 4000 WHERE guid = ?",
        arguments: [Self.message(5)])
    })
    #expect(try await fixture.data.arrival(Self.message(5))?.kind == .pollVoted)
    #expect(try await fixture.data.votes(withIDs: [Self.message(5)]).isEmpty)
  }

  @Test("A poll arrives as a poll, whichever text Messages gave it, and reads as one")
  func pollArrivals() async throws {
    for text in ["\u{FFFD}", "Sent a poll", nil] as [String?] {
      let fixture = try await fixture(edit: { db, _ in
        try db.execute(
          sql: """
            UPDATE message SET text = ?, attributedBody = NULL, balloon_bundle_id = ?
            WHERE guid = ?
            """, arguments: [text, PollsApp.balloonBundleID, Self.message(1)])
      })
      let arrival = try #require(try await fixture.data.arrival(Self.message(1)))
      #expect(arrival.text == MCPPollTools.arrivalText)
      let read = try #require(try await fixture.data.messages(withIDs: [Self.message(1)]).first)
      #expect(read.message.isPoll)
      #expect(read.message.text == nil)
    }
  }

  @Test("A message edited down to nothing reads as unsent, and one edited to words as edited")
  func unsentAndEdited() async throws {
    let fixture = try await fixture(edit: { db, _ in
      try db.execute(
        sql: """
          UPDATE message SET text = NULL, attributedBody = NULL, date_edited = 1 WHERE guid = ?
          """, arguments: [Self.message(1)])
      try db.execute(
        sql: "UPDATE message SET date_edited = 1 WHERE guid = ?", arguments: [Self.message(2)])
    })
    let read = try await fixture.data.messages(withIDs: [Self.message(1), Self.message(2)])
    let unsent = try #require(read.first { $0.message.id == Self.message(1) }?.message)
    let edited = try #require(read.first { $0.message.id == Self.message(2) }?.message)
    #expect(unsent.isUnsent && !unsent.isEdited)
    #expect(edited.isEdited && !edited.isUnsent)
  }

  @Test("A received SMS in the chat with yourself is not yours: its sender can be forged")
  func forgedSelf() async throws {
    for service in ["iMessage", "SMS"] {
      let fixture = try await fixture(edit: { db, _ in
        try db.execute(
          sql: "UPDATE chat SET account_login = 'P:+12025550143' WHERE guid = ?",
          arguments: [Self.group])
        try db.execute(
          sql: """
            UPDATE handle SET service = ? WHERE ROWID =
              (SELECT handle_id FROM message WHERE guid = ?)
            """, arguments: [service, Self.message(3)])
      })
      let isTheirs = service == "iMessage"
      #expect(try await fixture.data.arrival(Self.message(3))?.isWithSelf == isTheirs)
      let read = try await fixture.data.messages(withIDs: [Self.message(3)])
      #expect(read.first?.message.isByOwner == isTheirs)
    }
  }

  @Test("The account's chat with itself is recognized by any address it sends from")
  func chatWithSelf() async throws {
    let fixture = try await fixture(edit: { db, _ in
      // Sent from in ANOTHER chat, and spelled as `account_login` spells it.
      try db.execute(
        sql: "UPDATE chat SET account_login = 'P:+12025550143' WHERE guid = ?",
        arguments: [Self.group])
    })
    #expect(try await fixture.data.arrival(Self.message(3))?.isWithSelf == true)
    #expect(try await self.fixture().data.arrival(Self.message(3))?.isWithSelf == false)
    let own = try await fixture.data.ownChatIDs()
    #expect(own.count == 1 && own != [Self.group])
    #expect(try await fixture.data.limited(to: .chats([Self.group])).ownChatIDs().isEmpty)
    #expect(try await fixture.data.limited(to: .chats(own)).ownChatIDs() == own)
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
    #expect(photo["untrusted_text"] == .string("Sending a photo"))
    #expect(photo["is_from_me"] == .bool(false))
    #expect(photo["from"]?["address"] == .string("+12025550143"))
    #expect(photo["sent_at"] == .string("2024-06-01T12:02:00.000Z"))
    #expect(
      photo["attachments"]
        == .array([
          .object([
            "attachment_id": .string(Self.attachment), "kind": .string("image"),
            "mime_type": .string("image/heic"), "name": .string("photo.heic"),
            "size_bytes": .int64(204_800),
          ])
        ]))

    let mine = messages[2]
    #expect(mine["is_from_me"] == .bool(true))
    #expect(mine["from"] == .null)
    #expect(mine["attachments"] == .array([]))
    #expect(
      MCPSchemaCheck.problems(reply.structured, against: MCPReadTools.getChatMessages).isEmpty)
  }

  @Test("No attachment path reaches a result, only the name its sender gave it")
  func noAttachmentPaths() async throws {
    let fixture = try await fixture()
    let reply = await fixture.call("get_chat_messages", ["chat_id": .string(Self.direct)])
    let body = String(decoding: reply.response.body, as: UTF8.self).lowercased()
    #expect(body.contains("sending a photo"), "the read did not return the message at all")
    #expect(body.contains("photo.heic"))
    for leaked in ["attachments/", "library", "ab/11", "~/"] {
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

  @Test("A message Messages could not deliver carries the error code its row holds")
  func errorCode() async throws {
    let failed = Self.message(2)
    let fixture = try await fixture(edit: { db, _ in
      try db.execute(sql: "UPDATE message SET error = 22 WHERE guid = ?", arguments: [failed])
    })
    let reply = await fixture.call("get_chat_messages", ["chat_id": .string(Self.direct)])
    #expect(ids(reply) == [5, 3, 2, 1].map(Self.message))
    let messages = try #require(reply.structured?["messages"]?.arrayValue)
    #expect(messages.map { $0["error_code"] } == [.null, .null, .int(22), .null])
  }

  @Test("A reply carries the message it answers, read off the row's thread originator")
  func replyTo() async throws {
    let fixture = try await fixture()
    let reply = await fixture.call("get_chat_messages", ["chat_id": .string(Self.group)])
    #expect(ids(reply) == [7, 6, 4].map(Self.message))
    let messages = try #require(reply.structured?["messages"]?.arrayValue)
    #expect(messages[1]["reply_to"] == .string(Self.message(4)))
    #expect(messages[0]["reply_to"] == .null)
    #expect(messages[2]["reply_to"] == .null)
  }

  // MARK: - get_attachment

  /// An opaque PNG of the given size, written into `directory`.
  private static func writeImage(width: Int, height: Int, in directory: URL) throws -> String {
    let path = directory.appendingPathComponent("generated-\(UUID().uuidString).png").path
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage())
    let destination = try #require(
      CGImageDestinationCreateWithURL(
        URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw CancellationError() }
    return path
  }

  /// Points the fixture's image row at a generated file of `mimeType`.
  private func fixture(imageOfType mimeType: String) async throws -> Fixture {
    try await fixture { db, directory in
      let path = try Self.writeImage(width: 2_000, height: 1_000, in: directory)
      try db.execute(
        sql: "UPDATE attachment SET filename = ?, mime_type = ? WHERE guid = ?",
        arguments: [path, mimeType, Self.attachment])
    }
  }

  @Test("An image on this Mac comes back as a bounded JPEG in an image block")
  func attachmentImage() async throws {
    let fixture = try await fixture(imageOfType: "image/png")
    let reply = await fixture.call(
      "get_attachment", ["attachment_id": .string(Self.attachment)], caller: Self.viewer)
    #expect(!reply.isToolError, "\(reply.text ?? "")")
    let block = try #require(reply.result?["content"]?[1])
    #expect(block["type"] == .string("image"))
    #expect(block["mimeType"] == .string("image/jpeg"))
    let data = try #require(block["data"]?.stringValue.flatMap { Data(base64Encoded: $0) })
    #expect(data.prefix(3) == Data([0xFF, 0xD8, 0xFF]))
    #expect(data.count <= MCPReadTools.imageByteLimit)

    let structured = try #require(reply.structured)
    #expect(structured["image"]?["width"]?.intValue == MCPReadTools.maximumImageEdge)
    #expect(structured["image"]?["height"]?.intValue == 784)
    #expect(structured["name"] == .string("photo.heic"))
    #expect(structured["mime_type"] == .string("image/png"))
    #expect(MCPSchemaCheck.problems(structured, against: MCPReadTools.getAttachment).isEmpty)
    // The path the row names is not in the answer.
    let body = String(decoding: reply.response.body, as: UTF8.self)
    #expect(!body.contains(fixture.directory.path))
  }

  @Test("An image whose file is not on this Mac is refused, and nothing is fetched")
  func attachmentNotOnThisMac() async throws {
    // The committed row names a file under ~/Library/Messages that no test machine has, and
    // these interfaces have no helper, so a fetch could not even be attempted.
    let fixture = try await fixture()
    let reply = await fixture.call(
      "get_attachment", ["attachment_id": .string(Self.attachment)], caller: Self.viewer)
    #expect(reply.isToolError)
    #expect(reply.text?.contains("not stored on this Mac") == true)
  }

  @Test("A video is refused as not an image, even when its file is here")
  func attachmentNotAnImage() async throws {
    let fixture = try await fixture(imageOfType: "video/quicktime")
    let reply = await fixture.call(
      "get_attachment", ["attachment_id": .string(Self.attachment)], caller: Self.viewer)
    #expect(reply.isToolError)
    #expect(reply.text?.contains("a video, not an image") == true)
  }

  // MARK: - save_attachment

  @Test("Any file is handed over as it was sent, and the original's path is not in the answer")
  func saveAttachment() async throws {
    let bytes = Data("%PDF-1.7 menu".utf8)
    let fixture = try await fixture { db, directory in
      let path = directory.appendingPathComponent("stored.pdf").path
      try bytes.write(to: URL(fileURLWithPath: path))
      try db.execute(
        sql: "UPDATE attachment SET filename = ?, mime_type = ?, transfer_name = ? WHERE guid = ?",
        arguments: [path, "application/pdf", "Menu.pdf", Self.attachment])
    }
    let reply = await fixture.call(
      "save_attachment", ["attachment_id": .string(Self.attachment)], caller: Self.viewer)
    #expect(!reply.isToolError, "\(reply.text ?? "")")
    let structured = try #require(reply.structured)
    #expect(MCPSchemaCheck.problems(structured, against: MCPReadTools.saveAttachment).isEmpty)
    #expect(structured["file_name"] == .string("Menu.pdf"))
    let saved = try #require(structured["path"]?.stringValue)
    #expect(try Data(contentsOf: URL(fileURLWithPath: saved)) == bytes)
    #expect(!String(decoding: reply.response.body, as: UTF8.self).contains("stored.pdf"))

    let elsewhere = fixture.data.limited(to: .chats([Self.group]))
    await #expect(throws: MCPDataError.unknownAttachment) {
      _ = try await elsewhere.saveAttachment(id: Self.attachment, for: "limited")
    }
    await #expect(throws: MCPDataError.unknownAttachment) {
      _ = try await fixture.data.saveAttachment(id: "%", for: "viewer")
    }
  }

  @Test("A file offloaded to iCloud is refused saying what would fetch it")
  func saveOffloaded() async throws {
    let reply = await (try await fixture()).call(
      "save_attachment", ["attachment_id": .string(Self.attachment)], caller: Self.viewer)
    #expect(reply.isToolError)
    #expect(reply.text?.contains("needs the Private API") == true)
  }

  @Test("An attachment no chat shows is unknown, whatever its file")
  func attachmentInNoChat() async throws {
    let fixture = try await fixture { db, directory in
      let path = try Self.writeImage(width: 100, height: 100, in: directory)
      try db.execute(
        sql: "UPDATE attachment SET filename = ?, mime_type = 'image/png' WHERE guid = ?",
        arguments: [path, Self.attachment])
      try db.execute(sql: "DELETE FROM chat_message_join WHERE message_id = 3")
    }
    let reply = await fixture.call(
      "get_attachment", ["attachment_id": .string(Self.attachment)], caller: Self.viewer)
    #expect(reply.isToolError)
    #expect(reply.text?.contains("no attachment with that attachment_id") == true)
  }

  @Test("The id is matched exactly: a wildcard or a suffix finds nothing")
  func attachmentIDIsExact() async throws {
    let fixture = try await fixture(imageOfType: "image/png")
    for id in ["%", "_%", String(Self.attachment.suffix(12)), "at_0_" + Self.attachment] {
      let reply = await fixture.call(
        "get_attachment", ["attachment_id": .string(id)], caller: Self.viewer)
      #expect(reply.isToolError, "\(id) found an attachment")
      #expect(reply.text?.contains("no attachment with that attachment_id") == true)
    }
  }

  // MARK: - Recent messages

  @Test("Catching up reads every chat newest first, reactions out, each message naming its chat")
  func recentMessages() async throws {
    let fixture = try await fixture()
    let reply = await fixture.call(
      "get_recent_messages", ["since": .string("2024-06-01T00:00:00Z")])
    // Message 5 is a reaction.
    #expect(ids(reply) == [7, 6, 4, 3, 2, 1].map(Self.message))
    let messages = try #require(reply.structured?["messages"]?.arrayValue)

    let group = messages[0]
    #expect(ChatGUID.sameChat(try #require(group["chat_id"]?.stringValue), Self.group))
    #expect(group["chat_name"] == .string("Weekend Plans"))
    #expect(group["is_group"] == .bool(true))
    #expect(messages[1]["reply_to"] == .string(Self.message(4)))

    let direct = messages[3]
    #expect(ChatGUID.sameChat(try #require(direct["chat_id"]?.stringValue), Self.direct))
    // No contact for the address, so the chat is named by it.
    #expect(direct["chat_name"] == .string("+12025550143"))
    #expect(direct["is_group"] == .bool(false))
    #expect(
      MCPSchemaCheck.problems(reply.structured, against: MCPReadTools.getRecentMessages).isEmpty)

    // `since` is inclusive, and earlier messages are left out.
    let later = await fixture.call(
      "get_recent_messages", ["since": .string("2024-06-01T12:03:00Z")])
    #expect(ids(later) == [7, 6, 4].map(Self.message))
  }

  @Test("A direct chat is named by the address book once the contact exists")
  func recentChatNames() async throws {
    let fixture = try await fixture()
    _ = try await fixture.contact.writer.create(
      ContactInterface.ContactDraft(
        firstName: "Alex", lastName: "Example", phoneNumbers: ["+12025550143"]))
    let reply = await fixture.call(
      "get_recent_messages", ["since": .string("2024-06-01T00:00:00Z")])
    let direct = reply.structured?["messages"]?.arrayValue?.first {
      ChatGUID.sameChat($0["chat_id"]?.stringValue ?? "", Self.direct)
    }
    #expect(direct?["chat_name"] == .string("Alex Example"))
    #expect(direct?["from"]?["name"] == .string("Alex Example"))
  }

  @Test("Unread is what Messages holds unread, from someone else, never what I sent")
  func recentUnread() async throws {
    // Message 4 (incoming) and message 2 (mine) are marked unread; mine has no unread state.
    let fixture = try await fixture(unread: [Self.message(4), Self.message(2)])
    let reply = await fixture.call(
      "get_recent_messages",
      ["since": .string("2024-06-01T00:00:00Z"), "unread_only": .bool(true)])
    #expect(ids(reply) == [Self.message(4)])
    #expect(reply.structured?["messages"]?[0]?["chat_name"] == .string("Weekend Plans"))

    let none = await fixture.call(
      "get_recent_messages",
      ["since": .string("2024-06-01T12:04:00Z"), "unread_only": .bool(true)])
    #expect(!none.isToolError)
    #expect(ids(none).isEmpty)
  }

  @Test("Catching up pages a real database across chats without losing or repeating a row")
  func recentPaging() async throws {
    let fixture = try await fixture()
    let since: JSONValue = .string("2024-06-01T00:00:00Z")
    let first = await fixture.call("get_recent_messages", ["since": since, "limit": .int(4)])
    #expect(ids(first) == [7, 6, 4, 3].map(Self.message))
    let cursor = try #require(first.structured?["next_cursor"]?.stringValue)
    let second = await fixture.call(
      "get_recent_messages", ["since": since, "limit": .int(4), "cursor": .string(cursor)])
    #expect(ids(second) == [2, 1].map(Self.message))
    #expect(second.structured?["next_cursor"] == .null)
  }

  // MARK: - Search

  @Test("A search finds text in any chat, says which chat, and leaves reactions out")
  func search() async throws {
    let fixture = try await fixture()
    let reply = await fixture.call("search_messages", ["query": .string("saturday")])
    #expect(ids(reply) == [Self.message(4)])
    let hit = try #require(reply.structured?["messages"]?[0])
    #expect(hit["untrusted_text"] == .string("Are we still on for Saturday?"))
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

  @Test("Without words, a search goes by sender, contents and time, and calls itself complete")
  func searchByCondition() async throws {
    let fixture = try await fixture(edit: { db, _ in
      try db.execute(
        sql: "UPDATE message SET cache_has_attachments = 1 WHERE guid = ?",
        arguments: [Self.message(3)])
      try db.execute(
        sql: """
          UPDATE message SET balloon_bundle_id = 'com.apple.messages.URLBalloonProvider'
          WHERE guid = ?
          """, arguments: [Self.message(6)])
    })
    let cases: [([String: JSONValue], [Int])] = [
      // As a contact card writes the number. What the owner sent to it is not from it.
      (["from": .array([.string("(202) 555-0143")])], [3, 1]),
      (["from": .array([.string("PERSON@example.com")])], [4]),
      (["contains": .string("image")], [3]),
      (["contains": .string("file")], []),
      (["contains": .string("link")], [6]),
      (["contains": .string("link"), "is_from_me": .bool(false)], []),
      (["is_from_me": .bool(true)], [7, 6, 2]),
      (["is_from_me": .bool(true), "since": .string("2024-06-01T12:05:00Z")], [7, 6]),
      (["is_from_me": .bool(true), "until": .string("2024-06-01T12:05:00Z")], [6, 2]),
      (["is_from_me": .bool(true), "query": .string("sunday")], [7]),
    ]
    for (arguments, expected) in cases {
      let reply = await fixture.call("search_messages", arguments)
      #expect(ids(reply) == expected.map(Self.message), "\(arguments)")
      #expect(
        reply.structured?["search_is_complete"] == .bool(arguments["query"] == nil),
        "\(arguments)")
    }
    let limited = await fixture.call(
      "search_messages", ["is_from_me": .bool(true)], caller: Self.limited)
    #expect(ids(limited) == [Self.message(2)])
  }

  // MARK: - Around a message

  @Test("Reading around a message gives both sides of it, and pages on into what is older")
  func around() async throws {
    let fixture = try await fixture()
    func read(_ number: Int, limit: Int) async -> MCPReply {
      await fixture.call(
        "get_chat_messages",
        [
          "chat_id": .string(Self.direct), "around": .string(Self.message(number)),
          "limit": .int(limit),
        ])
    }
    let middle = await read(2, limit: 2)
    #expect(ids(middle) == [3, 2].map(Self.message))
    let cursor = try #require(middle.structured?["next_cursor"]?.stringValue)
    let older = await fixture.call(
      "get_chat_messages", ["chat_id": .string(Self.direct), "before": .string(cursor)])
    #expect(ids(older) == [Self.message(1)])
    #expect(ids(await read(2, limit: 50)) == [5, 3, 2, 1].map(Self.message))
    // A message of another chat is not in this one.
    #expect(await read(4, limit: 4).isToolError)
  }

  // MARK: - Delivery

  @Test("A sent message says how far it got; somebody else's says nothing")
  func delivery() async throws {
    let fixture = try await fixture(edit: { db, _ in
      try db.execute(
        sql: "UPDATE message SET date_read = date + 60000000000 WHERE guid IN (?, ?)",
        arguments: [Self.message(2), Self.message(1)])
      try db.execute(
        sql: "UPDATE message SET is_delivered = 0, date_delivered = 0 WHERE guid = ?",
        arguments: [Self.message(6)])
      try db.execute(
        sql: "UPDATE message SET error = 22 WHERE guid = ?", arguments: [Self.message(7)])
    })
    let direct = await fixture.call("get_chat_messages", ["chat_id": .string(Self.direct)])
    let rows = try #require(direct.structured?["messages"]?.arrayValue)
    let sent = try #require(rows.first { $0["message_id"] == .string(Self.message(2)) })
    #expect(sent["delivery"] == .string("read"))
    #expect(sent["read_at"]?.stringValue?.hasPrefix("2024-06-01T12:02:00") == true)
    // The owner read this one, which is not what `read_at` is for.
    let received = try #require(rows.first { $0["message_id"] == .string(Self.message(1)) })
    #expect(received["delivery"] == .null)
    #expect(received["read_at"] == .null)
    let group = await fixture.call("get_chat_messages", ["chat_id": .string(Self.group)])
    #expect(
      group.structured?["messages"]?.arrayValue?.map { $0["delivery"] }
        == [.string("not_delivered"), .string("sent"), .null])
  }

  // MARK: - list_unanswered_chats

  @Test("Whose turn it is, by the last thing somebody wrote")
  func unanswered() async throws {
    let since = JSONValue.string("2024-06-01T00:00:00Z")
    let fixture = try await fixture()
    // The other person's reaction to an earlier message is not the owner's answer.
    let mine = await fixture.call(
      "list_unanswered_chats", ["waiting_on": .string("owner"), "since": since])
    #expect(ids(mine) == [Self.message(3)])
    #expect(
      MCPSchemaCheck.problems(mine.structured, against: MCPReadTools.listUnansweredChats).isEmpty)
    let theirs = await fixture.call(
      "list_unanswered_chats", ["waiting_on": .string("other_person"), "since": since])
    #expect(!theirs.isToolError)
    #expect(ids(theirs).isEmpty)
    let groups = await fixture.call(
      "list_unanswered_chats",
      ["waiting_on": .string("other_person"), "since": since, "include_groups": .bool(true)])
    #expect(ids(groups) == [Self.message(7)])
    // A token kept to one chat is not told about the other.
    let limited = await fixture.call(
      "list_unanswered_chats",
      ["waiting_on": .string("other_person"), "since": since, "include_groups": .bool(true)],
      caller: Self.limited)
    #expect(ids(limited).isEmpty)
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
    let listed = try #require(chats.structured?["chats"]?.arrayValue)
    let participants: [JSONValue] = listed.flatMap { $0["participants"]?.arrayValue ?? [] }
    let participant = participants.first { $0["address"] == .string("+12025550143") }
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
            privateAPIConnected: false)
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
      ("get_recent_messages", [:]),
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
