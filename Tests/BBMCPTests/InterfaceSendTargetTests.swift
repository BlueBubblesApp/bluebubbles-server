//  InterfaceSendTargetTests
//  Which chat a `chat_id` names for a send, against Apple's schema.
//
//  The sending rules are proved against a scripted target (`SendPolicyTests`). What they
//  rest on is proved here: that two identifiers are one chat exactly when the interfaces
//  resolve them to one row, that an identifier naming a service is held to that service, and
//  that a message belongs to the chat it is in and no other. An allowlist is only as tight
//  as this resolution.
//
//  Asserted against the committed Sonoma fixture, a database that still separates services:
//  row 1 is the iMessage chat with one address, row 2 a group named "Weekend Plans", and row
//  3 the SMS chat with a second address. Nothing here sends: the sender is unreachable.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBContacts
import BBCore
import BBIMessage
import BBInterfaces
import BBPersistence
import BBSerialization
import BBTestSupport
import Foundation
import GRDB
import Testing

@testable import BBMCP

@Suite("MCP send target over the interfaces", .removingChatDBCopies)
struct InterfaceSendTargetTests {

  private func target(helperConnected: Bool = false) async throws -> InterfaceDataSource {
    let path = try CommittedChatDB.copy()
    let database = try ReadOnlyDatabase(path: path.path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 14)
    let repository = ChatDatabase(database: database, profile: profile)
    let serializer = MessageSerializer()
    let appDatabase = try AppDatabase.inMemory(contributors: [ContactsSchema.self])
    let interfaces = ServerInterfaces(
      message: MessageInterfaces(
        subscription: .unenforced, chatDatabase: repository, serializer: serializer,
        staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender),
      chat: ChatInterface(
        subscription: .unenforced, chatDatabase: repository, serializer: serializer,
        appleScript: InterfaceFixtures.noSender),
      handle: HandleInterface(chatDatabase: repository),
      attachment: AttachmentInterface(chatDatabase: repository))
    return InterfaceDataSource(
      interfaces: { interfaces },
      contacts: ContactInterface(
        index: ContactIndex(database: appDatabase),
        avatars: ContactAvatarStore(
          directory: path.deletingLastPathComponent().appendingPathComponent("avatars")),
        isEnabled: { false }),
      status: {
        MCPServerStatus(
          serverVersion: "9.9.9", macOSVersion: "14.6.1", searchIndexReady: false,
          privateAPIConnected: helperConnected)
      })
  }

  private func row(_ chatID: String, in target: InterfaceDataSource) async throws -> Int64? {
    do {
      return try await target.chat(chatID).row
    } catch MCPDataError.unknownChat {
      return nil
    }
  }

  @Test("Every spelling that names a chat resolves to its one row")
  func spellingsShareARow() async throws {
    let target = try await target()
    #expect(try await row("iMessage;-;+12025550143", in: target) == 1)
    #expect(try await row("any;-;+12025550143", in: target) == 1)
    #expect(try await row("iMessage;+;chat000000000000000001", in: target) == 2)
    #expect(try await row("SMS;-;+12025550144", in: target) == 3)
    // An iMessage request falls back to the address's SMS chat when it has no other.
    #expect(try await row("iMessage;-;+12025550144", in: target) == 3)
  }

  @Test("An identifier naming SMS is not the iMessage chat, and an unknown one is no chat")
  func serviceIsAnInstruction() async throws {
    let target = try await target()
    #expect(try await row("SMS;-;+12025550143", in: target) == nil)
    #expect(try await row("RCS;-;+12025550143", in: target) == nil)
    #expect(try await row("iMessage;-;+12025550199", in: target) == nil)
    #expect(try await row("not a chat", in: target) == nil)
  }

  @Test("A chat is named by its own name, else by the people in it")
  func names() async throws {
    let target = try await target()
    #expect(try await target.chat("iMessage;+;chat000000000000000001").name == "Weekend Plans")
    // With the Contacts integration off, the address is the name there is.
    #expect(try await target.chat("iMessage;-;+12025550143").name == "+12025550143")

    #expect(InterfaceDataSource.chatName(displayName: "", participants: []) == "a chat")
    #expect(
      InterfaceDataSource.chatName(displayName: nil, participants: ["Ana", "Ben"]) == "Ana, Ben")
    #expect(
      InterfaceDataSource.chatName(displayName: nil, participants: ["A", "B", "C", "D", "E"])
        == "A, B, C and 2 more")
  }

  @Test("A message belongs to the chat it is in, and to no other")
  func messageMembership() async throws {
    let target = try await target()
    let direct = try await target.chat("iMessage;-;+12025550143")
    let group = try await target.chat("iMessage;+;chat000000000000000001")
    let inDirect = "11111111-0000-0000-0000-000000000001"
    let inGroup = "11111111-0000-0000-0000-000000000004"
    #expect(try await target.isMessage(inDirect, in: direct))
    #expect(try await target.isMessage(inDirect, in: group) == false)
    #expect(try await target.isMessage(inGroup, in: group))
    #expect(try await target.isMessage(inGroup, in: direct) == false)
    #expect(try await target.isMessage("no-such-message", in: direct) == false)
  }

  @Test("Reactions are available exactly when the helper is connected")
  func reactionsFollowTheHelper() async throws {
    #expect(try await target(helperConnected: false).privateAPIConnected() == false)
    #expect(try await target(helperConnected: true).privateAPIConnected())
  }

  @Test("With no readable message database, a chat cannot be resolved and nothing is sent")
  func unavailable() async throws {
    let target = InterfaceDataSource(
      interfaces: { nil },
      contacts: ContactInterface(
        index: ContactIndex(
          database: try AppDatabase.inMemory(contributors: [ContactsSchema.self]))),
      status: {
        MCPServerStatus(
          serverVersion: "9.9.9", macOSVersion: "14.6.1", searchIndexReady: false,
          privateAPIConnected: false)
      })
    await #expect(throws: MCPDataError.messagesUnavailable) {
      _ = try await target.chat("iMessage;-;+12025550143")
    }
    await #expect(throws: MCPDataError.messagesUnavailable) {
      _ = try await target.sendText(
        MCPOutgoingText(text: "BB test"), toChat: "iMessage;-;+12025550143")
    }
  }
}
