//  RequestedServiceReadTests
//  A chat GUID that names a service reads that service's conversation, and only that one.
//
//  Before macOS 26 an address can have an `iMessage;-;X` chat and an `SMS;-;X` chat, two rows
//  with their own messages. Every read matched a GUID across all its prefix spellings, so a
//  request for either answered with both: the SMS chat's messages listed under the iMessage
//  GUID, its count doubled, its participant listed twice. These drive every reader that
//  takes a chat GUID against both database shapes:
//
//  - LEGACY: the seed's `iMessage;-;<alice>` plus an `SMS;-;<alice>` twin with messages of
//    its own, which is a Sonoma or Sequoia database for a person reached on both services.
//  - MIGRATED: the seed with every GUID spelled `any;` (macOS 26 and later), where alice's
//    one chat holds an SMS message beside the iMessage ones. Every spelling of her GUID must
//    still read that whole chat, which is what the migration made necessary.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import Foundation
import Testing

@testable import BBIMessage

@Suite("A requested service is honored on reads")
struct RequestedServiceReadTests {

  private static let alice = ChatDatabaseFixture.aliceAddress
  private static let base = Date(timeIntervalSince1970: 1_700_000_000)
  private static let iMessageGUID = "iMessage;-;\(alice)"
  private static let smsGUID = "SMS;-;\(alice)"
  private static let anyGUID = "any;-;\(alice)"
  /// What the seed puts in alice's iMessage chat.
  private static let iMessageRows: Set<String> = ["MSG-0001", "MSG-0002", "MSG-0003"]
  private static let smsRows: Set<String> = ["SMS-0001", "SMS-0002"]

  /// The seed, plus alice's SMS conversation as a second row with two messages of its own.
  private func legacy() async throws -> (ChatDatabaseFixture, smsChat: Int64) {
    let fixture = try await ChatDatabaseFixture()
    let twin = try await fixture.insertChat(guid: Self.smsGUID, participant: 1)
    try await fixture.insertMessage(
      guid: "SMS-0001", at: Self.base.addingTimeInterval(10), chat: Int(twin), service: "SMS")
    try await fixture.insertMessage(
      guid: "SMS-0002", at: Self.base.addingTimeInterval(20), fromMe: true, chat: Int(twin),
      service: "SMS")
    try await fixture.markRead(guid: "SMS-0001", at: Self.base.addingTimeInterval(30))
    return (fixture, twin)
  }

  /// The seed spelled as macOS 26 spells it, with an SMS message in alice's one chat.
  private func migrated() async throws -> ChatDatabaseFixture {
    let fixture = try await ChatDatabaseFixture(macOS26GUIDs: true)
    try await fixture.insertMessage(
      guid: "SMS-0001", at: Self.base.addingTimeInterval(10), chat: 1, service: "SMS")
    return fixture
  }

  private func guids(
    _ fixture: ChatDatabaseFixture, _ query: MessageQuery
  ) async throws -> Set<String> {
    Set(try await fixture.repository.messageReads.messages(query).map(\.guid))
  }

  // MARK: - Legacy: two rows for one address

  @Test("The chat lookup answers with the row the GUID named")
  func chatLookup() async throws {
    let (fixture, sms) = try await legacy()
    defer { fixture.tearDown() }
    let reads = fixture.repository.chatReads

    #expect(try await reads.chat(guid: Self.smsGUID)?.rowID == sms)
    #expect(try await reads.chat(guid: Self.smsGUID)?.serviceName == "SMS")
    #expect(try await reads.chat(guid: Self.iMessageGUID)?.rowID == 1)
    #expect(try await reads.chats(guid: Self.smsGUID).map(\.rowID) == [sms])
    #expect(try await reads.chats(guid: Self.iMessageGUID).map(\.rowID) == [1])
    // A prefix in another case is the same request, not a miss.
    #expect(try await reads.chat(guid: "sms;-;\(Self.alice)")?.rowID == sms)
    // `any;` names no service, so it names both rows.
    #expect(Set(try await reads.chats(guid: Self.anyGUID).map(\.rowID)) == [1, sms])
  }

  @Test("A list of chats resolves to the rows a lookup of each one answers")
  func chatListLookup() async throws {
    let (fixture, sms) = try await legacy()
    defer { fixture.tearDown() }
    let reads = fixture.repository.chatReads
    let asked = [Self.iMessageGUID, Self.smsGUID, Self.anyGUID, "sms;-;\(Self.alice)", "nothing"]

    let rows = try await reads.rowIDs(ofChats: asked + asked)
    #expect(rows[Self.iMessageGUID] == 1)
    #expect(rows[Self.smsGUID] == sms)
    for guid in asked {
      #expect(try await reads.chat(guid: guid)?.rowID == rows[guid], "\(guid)")
    }
    #expect(try await reads.rowIDs(ofChats: []).isEmpty)
    // More than one statement's worth, with the known ones in different parts.
    let many = (0..<450).map { "any;-;nobody\($0)@example.com" }
    #expect(try await reads.rowIDs(ofChats: many + asked) == rows)
  }

  @Test("A conversation's participants are listed once, from its own row")
  func participants() async throws {
    let (fixture, _) = try await legacy()
    defer { fixture.tearDown() }
    // Both rows hold alice; matching both listed her twice.
    let listed = try await fixture.repository.chatReads.participants(chatGUID: Self.smsGUID)
    #expect(listed.map(\.id) == [Self.alice])
  }

  @Test("A listing reads only the requested conversation, through either scoping")
  func listing() async throws {
    let (fixture, sms) = try await legacy()
    defer { fixture.tearDown() }
    let repository = fixture.repository

    #expect(await repository.chatRowIDs(for: Self.smsGUID) == [sms])
    #expect(await repository.chatRowIDs(for: Self.iMessageGUID) == [1])
    #expect(try await guids(fixture, MessageQuery(chatGUID: Self.smsGUID)) == Self.smsRows)
    #expect(
      try await guids(fixture, MessageQuery(chatGUID: Self.iMessageGUID)) == Self.iMessageRows)

    // The path a GUID that resolved to nothing takes: the clause itself, not the ROWIDs.
    let unresolved = try await repository.messageReads.messages(
      await repository.resolve(MessageQuery(chatGUID: Self.smsGUID), scopingChat: .byClause))
    #expect(Set(unresolved.map(\.guid)) == Self.smsRows)

    #expect(
      try await guids(fixture, MessageQuery(chatGUID: Self.anyGUID))
        == Self.iMessageRows.union(Self.smsRows))
  }

  @Test("Counts are of the requested conversation, from the join and from the message table")
  func counts() async throws {
    let (fixture, _) = try await legacy()
    defer { fixture.tearDown() }
    let counts = fixture.repository.countReads

    for countTheJoin in [true, false] {
      #expect(
        try await counts.messageCount(
          MessageQuery(chatGUID: Self.smsGUID), countingTheJoinWherePossible: countTheJoin) == 2)
      #expect(
        try await counts.messageCount(
          MessageQuery(chatGUID: Self.iMessageGUID), countingTheJoinWherePossible: countTheJoin)
          == 3)
    }
    // A window, which counts from the join against its own copy of the date.
    let window = MessageQuery(chatGUID: Self.smsGUID, after: Self.base.addingTimeInterval(15))
    #expect(try await counts.messageCount(window) == 1)
    #expect(
      try await counts.messageCount(MessageQuery(chatGUID: Self.smsGUID, onlyFromMe: true)) == 1)

    // Updated: only SMS-0001 was read, and the seed's iMessage rows were delivered.
    let since = MessageQuery(chatGUID: Self.smsGUID, after: Self.base.addingTimeInterval(-60))
    #expect(try await counts.updatedMessageCount(since) == 1)
    #expect(
      try await counts.updatedMessageCount(
        MessageQuery(chatGUID: Self.iMessageGUID, after: Self.base.addingTimeInterval(-60))) == 3)

    // Media: the seed's one attachment is in the iMessage conversation.
    #expect(try await counts.mediaCounts(chatGUID: Self.smsGUID).isEmpty)
    #expect(try await counts.mediaCounts(chatGUID: Self.iMessageGUID).values.reduce(0, +) == 1)
  }

  @Test("The `chat.guid` where filter scopes to the requested conversation")
  func whereFilter() async throws {
    let (fixture, _) = try await legacy()
    defer { fixture.tearDown() }
    let sms = MessageQuery(filters: [.chatGUID(Self.smsGUID)])
    #expect(try await guids(fixture, sms) == Self.smsRows)
    #expect(try await fixture.repository.countReads.messageCount(sms) == 2)
    #expect(
      try await guids(fixture, MessageQuery(filters: [.chatGUID(Self.iMessageGUID)]))
        == Self.iMessageRows)
  }

  @Test("An SMS request with no SMS conversation finds nothing, never the iMessage one")
  func strictMiss() async throws {
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    let repository = fixture.repository

    // Alice has only an iMessage chat here; an RCS request is held to the same rule.
    for guid in ["SMS;-;\(Self.alice)", "RCS;-;\(Self.alice)"] {
      #expect(try await repository.chatReads.chat(guid: guid) == nil)
      #expect(await repository.chatRowIDs(for: guid) == nil)
      #expect(try await guids(fixture, MessageQuery(chatGUID: guid)).isEmpty)
      #expect(try await repository.countReads.messageCount(MessageQuery(chatGUID: guid)) == 0)
      #expect(try await guids(fixture, MessageQuery(filters: [.chatGUID(guid)])).isEmpty)
    }
  }

  @Test("An iMessage request with no iMessage conversation falls back to the SMS one")
  func iMessageFallsBack() async throws {
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    let repository = fixture.repository
    // Carol's only chat is `SMS;-;<carol>`, row 3, with one message.
    let carol = "iMessage;-;\(ChatDatabaseFixture.carolAddress)"

    #expect(try await repository.chatReads.chat(guid: carol)?.rowID == 3)
    #expect(try await guids(fixture, MessageQuery(chatGUID: carol)) == ["MSG-0006"])
    #expect(try await repository.countReads.messageCount(MessageQuery(chatGUID: carol)) == 1)
    #expect(
      try await guids(fixture, MessageQuery(filters: [.chatGUID(carol)])) == ["MSG-0006"])
  }

  // MARK: - Migrated: one row per address

  @Test("Every spelling reads the one migrated chat, whatever services its messages used")
  func migratedDatabase() async throws {
    let fixture = try await migrated()
    defer { fixture.tearDown() }
    let repository = fixture.repository
    let everything = Self.iMessageRows.union(["SMS-0001"])

    for guid in [Self.anyGUID, Self.iMessageGUID, Self.smsGUID, "RCS;-;\(Self.alice)"] {
      #expect(try await repository.chatReads.chat(guid: guid)?.rowID == 1, "\(guid)")
      #expect(try await guids(fixture, MessageQuery(chatGUID: guid)) == everything, "\(guid)")
      #expect(try await repository.countReads.messageCount(MessageQuery(chatGUID: guid)) == 4)
      #expect(
        try await guids(fixture, MessageQuery(filters: [.chatGUID(guid)])) == everything)
      #expect(
        try await repository.chatReads.participants(chatGUID: guid).map(\.id)
          == [Self.alice])
    }
  }
}
