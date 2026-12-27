//  RequestedServiceTests
//  The routes' interfaces honor the service a chat GUID names, on reads and on sends.
//
//  The reads are driven through the interfaces the routes call: `ChatInterface.find` behind
//  `GET /chat/:guid`, `ChatInterface.messages` behind `GET /chat/:guid/message`,
//  `MessageReader.query`, `total` and `count` behind `POST /message/query` and the count
//  routes, and `EventHydrator` behind every `new-message` event. Against Apple's real Sequoia
//  schema (the committed fixture) with an SMS conversation added beside the fixture's
//  iMessage one for the same address, which is what a Sonoma or Sequoia Mac holds for a
//  person reached on both services; and against the same database rewritten the way macOS 26
//  migrates it, one `any;` row per address.
//
//  The sends are driven through `MessageSender` with a recording helper and a recording
//  AppleScript runner: what each backend is handed, and what a refusal becomes.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBAppleScript
import BBCore
import BBIMessage
import BBPersistence
import BBPrivateAPIContract
import BBSerialization
import BBTestSupport
import Foundation
import GRDB
import Testing
import os

@testable import BBInterfaces

@Suite("A requested service is honored", .removingChatDBCopies)
struct RequestedServiceTests {

  private static let address = "+12025550143"
  private static let iMessageGUID = "iMessage;-;\(address)"
  private static let smsGUID = "SMS;-;\(address)"
  private static let anyGUID = "any;-;\(address)"
  /// The committed fixture's direct chat: four messages, ROWIDs 1, 2, 3 and 5.
  private static let iMessageRows = Set(
    [1, 2, 3, 5].map { "11111111-0000-0000-0000-00000000000\($0)" })
  private static let smsRows: Set<String> = [
    "22222222-0000-0000-0000-000000000001", "22222222-0000-0000-0000-000000000002",
  ]

  /// The interfaces over a copy of the Sequoia fixture, shaped by `shape`.
  private struct Fixture {
    let messages: MessageInterfaces
    let chats: ChatInterface
    let repository: ChatDatabase
  }

  private enum Shape { case legacy, migrated }

  private func fixture(_ shape: Shape) async throws -> Fixture {
    let path = try CommittedChatDB.copy(.sequoia)
    let writer = try DatabaseQueue(path: path.path)
    try await writer.write { db in
      // The address's SMS handle, as Messages stores one: the same id, its own row.
      try db.execute(
        sql: "INSERT INTO handle (id, country, service) VALUES (?, 'us', 'SMS')",
        arguments: [Self.address])
      let smsHandle = db.lastInsertedRowID
      let chat: Int64
      switch shape {
      case .legacy:
        try db.execute(
          sql: """
            INSERT INTO chat (guid, style, chat_identifier, service_name, is_archived)
            VALUES (?, 45, ?, 'SMS', 0)
            """, arguments: [Self.smsGUID, Self.address])
        chat = db.lastInsertedRowID
        try db.execute(
          sql: "INSERT INTO chat_handle_join (chat_id, handle_id) VALUES (?, ?)",
          arguments: [chat, smsHandle])
      case .migrated:
        // What the macOS 26 migration does: every prefix rewritten to `any`, and one row per
        // address, so the SMS messages are in the address's one chat.
        try db.execute(sql: "UPDATE chat SET guid = 'any' || substr(guid, instr(guid, ';'))")
        chat = 1
      }
      for (index, guid) in Self.smsRows.sorted().enumerated() {
        let date: Int64 = 738_936_400_000_000_000 + Int64(index) * 60_000_000_000
        try db.execute(
          sql: """
            INSERT INTO message (guid, text, handle_id, service, date, is_from_me)
            VALUES (?, 'BB test sms', ?, 'SMS', ?, ?)
            """, arguments: [guid, smsHandle, date, index])
        try db.execute(
          sql: "INSERT INTO chat_message_join (chat_id, message_id, message_date) VALUES (?, ?, ?)",
          arguments: [chat, db.lastInsertedRowID, date])
      }
    }
    try writer.close()

    let database = try ReadOnlyDatabase(path: path.path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 15)
    let repository = ChatDatabase(database: database, profile: profile)
    let serializer = MessageSerializer()
    let messages = MessageInterfaces(
      subscription: .unenforced, chatDatabase: repository, serializer: serializer,
      staging: InterfaceFixtures.staging,
      appleScript: InterfaceFixtures.noSender)
    let chats = ChatInterface(
      subscription: .unenforced, chatDatabase: repository, serializer: serializer,
      messages: messages.reader,
      appleScript: InterfaceFixtures.noSender)
    return Fixture(messages: messages, chats: chats, repository: repository)
  }

  private func transcript(_ fixture: Fixture, _ guid: String) async throws -> Set<String> {
    Set(
      try await fixture.chats.messages(chatGUID: guid, query: MessageReader.Query(limit: 50))
        .map(\.row.guid))
  }

  // MARK: - Reads, legacy

  @Test("GET /chat/:guid answers with the conversation the GUID named")
  func chatLookup() async throws {
    let fixture = try await fixture(.legacy)
    #expect(try await fixture.chats.find(guid: Self.smsGUID)?.row.guid == Self.smsGUID)
    #expect(try await fixture.chats.find(guid: Self.iMessageGUID)?.row.guid == Self.iMessageGUID)
    #expect(try await fixture.chats.find(guid: Self.smsGUID)?.row.serviceName == "SMS")
  }

  @Test("GET /chat/:guid/message lists only the named conversation")
  func chatTranscript() async throws {
    let fixture = try await fixture(.legacy)
    #expect(try await transcript(fixture, Self.smsGUID) == Self.smsRows)
    #expect(try await transcript(fixture, Self.iMessageGUID) == Self.iMessageRows)
  }

  @Test("POST /message/query with a chatGuid, and its total, read only the named conversation")
  func messageQuery() async throws {
    let fixture = try await fixture(.legacy)
    let reader = fixture.messages.reader
    let sms = MessageReader.Query(chatGUID: Self.smsGUID, limit: 50, withChats: true)
    let page = try await reader.query(sms)
    #expect(Set(page.map(\.row.guid)) == Self.smsRows)
    // Every message on the page names the SMS chat and only it.
    #expect(page.allSatisfy { $0.relations.chats.map(\.guid) == [Self.smsGUID] })
    #expect(try await reader.total(sms) == 2)

    let filtered = MessageReader.Query(limit: 50, filters: [.chatGUID(Self.smsGUID)])
    #expect(Set(try await reader.query(filtered).map(\.row.guid)) == Self.smsRows)
    #expect(try await reader.total(filtered) == 2)

    #expect(try await reader.count(.init(chatGUID: Self.smsGUID)) == 2)
    #expect(try await reader.count(.init(chatGUID: Self.iMessageGUID)) == 4)
    #expect(try await reader.count(.init(chatGUID: Self.smsGUID, onlyFromMe: true)) == 1)
  }

  @Test("A new-message event names the SMS chat, with its participant once")
  func eventHydration() async throws {
    let fixture = try await fixture(.legacy)
    let message = try #require(
      try await fixture.repository.messageReads.message(guid: Self.smsRows.sorted()[0]))
    var hydrator = EventHydrator(chatDatabase: fixture.repository)
    let context = try #require(await hydrator.context(for: message, withParticipants: true))
    #expect(context.chats.map(\.guid) == [Self.smsGUID])
    #expect(context.participantsByChatGUID[Self.smsGUID]?.map(\.id) == [Self.address])
  }

  @Test("An SMS GUID with no SMS conversation is not found, rather than answered as iMessage")
  func strictMiss() async throws {
    let fixture = try await fixture(.legacy)
    let missing = "SMS;-;person@example.com"
    #expect(try await fixture.chats.find(guid: missing) == nil)
    await #expect(throws: InterfaceError.self) {
      _ = try await fixture.chats.messages(chatGUID: missing, query: MessageReader.Query())
    }
  }

  // MARK: - Reads, migrated

  @Test("On a migrated database every spelling reads the address's one chat")
  func migrated() async throws {
    let fixture = try await fixture(.migrated)
    for guid in [Self.anyGUID, Self.iMessageGUID, Self.smsGUID] {
      #expect(try await fixture.chats.find(guid: guid)?.row.guid == Self.anyGUID, "\(guid)")
      #expect(
        try await transcript(fixture, guid) == Self.iMessageRows.union(Self.smsRows), "\(guid)")
      #expect(try await fixture.messages.reader.count(.init(chatGUID: guid)) == 6)
    }
  }

  // MARK: - Sends

  @Test("The helper is handed the GUID as the client spelled it, prefix and all")
  func helperGetsTheRequestedSpelling() async throws {
    // The helper's service check reads the prefix, so a server that normalized the GUID
    // (to `any;`, say) on the way would switch that check off without a test failing.
    let helper = RecordingSender()
    let messages = MessageInterfaces(
      subscription: .unenforced, chatDatabase: try InterfaceFixtures.chatDatabase(),
      serializer: InterfaceFixtures.serializer,
      privateAPI: helper, staging: InterfaceFixtures.staging,
      appleScript: InterfaceFixtures.noSender)
    _ = try? await messages.sender.sendText(.init(chatGUID: Self.smsGUID, text: "BB test sms"))
    _ = try? await messages.sender.sendMultipart(
      .init(chatGUID: Self.smsGUID, parts: [MessagePart(text: "BB test sms")]))
    #expect(helper.chats == [Self.smsGUID, Self.smsGUID])
    #expect(helper.chats.compactMap { ChatIdentifier($0).requiredService } == ["SMS", "SMS"])
  }

  @Test("The helper's refusal reaches the client as the iMessage Error a failed send is")
  func helperRefusalIsAFailedSend() async throws {
    let refusal = try #require(ChatIdentifier(Self.smsGUID).refusal(sendingOn: "iMessage"))
    let helper = RecordingSender(refusal: .rejectedByMessages(reason: refusal))
    let messages = MessageInterfaces(
      subscription: .unenforced, chatDatabase: try InterfaceFixtures.chatDatabase(),
      serializer: InterfaceFixtures.serializer,
      privateAPI: helper, staging: InterfaceFixtures.staging,
      appleScript: InterfaceFixtures.noSender)
    let error = await #expect(throws: InterfaceError.self) {
      try await messages.sender.sendText(.init(chatGUID: Self.smsGUID, text: "BB test sms"))
    }
    guard case .messagesFailed(let sentence)? = error else {
      Issue.record("expected messagesFailed, got \(String(describing: error))")
      return
    }
    #expect(sentence.contains("asks for SMS"))
  }

  @Test("An AppleScript service mismatch reaches the client as a failed send, naming SMS")
  func appleScriptRefusalIsAFailedSend() async throws {
    let runner = RecordingScriptRunner.alwaysFailing(
      .executionFailed(number: MessagesScripts.serviceMismatchError, message: "mismatch"))
    let messages = MessageInterfaces(
      subscription: .unenforced, chatDatabase: try InterfaceFixtures.chatDatabase(),
      serializer: InterfaceFixtures.serializer,
      staging: InterfaceFixtures.staging, appleScript: AppleScriptMessageSender(runner: runner))
    let error = await #expect(throws: InterfaceError.self) {
      try await messages.sender.sendText(.init(chatGUID: Self.smsGUID, text: "BB test sms"))
    }
    guard case .messagesFailed(let sentence)? = error else {
      Issue.record("expected messagesFailed, got \(String(describing: error))")
      return
    }
    #expect(sentence.contains("asks for SMS"))
    #expect(runner.attempts == 1)
  }

  @Test("An AppleScript send's row is looked for in the conversation its service allows")
  func hydrationScope() {
    // SMS was checked to be on SMS, so its row is in the SMS chat alone.
    #expect(MessageSender.hydrationScope(Self.smsGUID) == Self.smsGUID)
    // iMessage may have gone out by Messages' own fallback, into the address's SMS row.
    #expect(MessageSender.hydrationScope(Self.iMessageGUID) == Self.anyGUID)
    #expect(MessageSender.hydrationScope(Self.anyGUID) == Self.anyGUID)
    #expect(MessageSender.hydrationScope("not a guid") == "not a guid")
  }

  @Test("A new one-to-one chat is the row on the service the create asked for")
  func createdChatMatchesTheService() {
    let both: [(guid: String, serviceName: String?)] = [
      (Self.iMessageGUID, "iMessage"), (Self.smsGUID, "SMS"),
    ]
    #expect(ChatInterface.chosenChat(both, for: .sms) == Self.smsGUID)
    #expect(ChatInterface.chosenChat(both.reversed(), for: .iMessage) == Self.iMessageGUID)
    // Only the iMessage row so far: an SMS create keeps waiting rather than take it.
    #expect(ChatInterface.chosenChat([both[0]], for: .sms) == nil)
    // ...and an iMessage create takes the SMS row, as Messages' own fallback would.
    #expect(ChatInterface.chosenChat([both[1]], for: .iMessage) == Self.smsGUID)
    // One row per address (macOS 26): it is the answer whatever it reports.
    #expect(ChatInterface.chosenChat([(Self.anyGUID, "iMessage")], for: .sms) == Self.anyGUID)
    #expect(ChatInterface.chosenChat(both, for: nil) == Self.iMessageGUID)
  }

  // MARK: - The rule, on both sides of the socket

  /// The helper cannot link BBCore, so `ChatIdentifier.requiredService` states the rule a
  /// second time. This holds the two to the same answer for every prefix a client can send.
  @Test(
    "The helper and the server agree which prefixes require their service",
    arguments: ["iMessage", "imessage", "SMS", "sms", "RCS", "rcs", "any", "ANY", "Jabber", ""])
  func bothSidesAgree(_ prefix: String) {
    let raw = "\(prefix);-;\(Self.address)"
    #expect(ChatIdentifier(raw).requiredService == ChatGUID(raw)?.requiredService?.rawValue)
  }

  @Test("The helper refuses a chat on another service, or one it cannot read, for SMS only")
  func helperRefusal() {
    let sms = ChatIdentifier(Self.smsGUID)
    #expect(sms.refusal(sendingOn: "SMS") == nil)
    #expect(sms.refusal(sendingOn: "sms") == nil)
    #expect(sms.refusal(sendingOn: "iMessage")?.contains("asks for SMS") == true)
    #expect(sms.refusal(sendingOn: nil) != nil)
    #expect(ChatIdentifier(Self.iMessageGUID).refusal(sendingOn: "SMS") == nil)
    #expect(ChatIdentifier(Self.anyGUID).refusal(sendingOn: nil) == nil)
  }
}

/// Records the chat each send names, then refuses it so nothing waits for a chat.db row.
private final class RecordingSender: PrivateAPIConnection, MessageSending, MessageMutation,
  MessageQuerying, ScheduledMessaging, PollControl
{
  private let recorded = OSAllocatedUnfairLock<[String]>(initialState: [])
  private let refusal: PrivateAPIError

  init(refusal: PrivateAPIError = .rejectedByMessages(reason: "recorded")) {
    self.refusal = refusal
  }

  var chats: [String] { recorded.withLock { $0 } }

  private func record(_ chat: ChatIdentifier) -> PrivateAPIError {
    recorded.withLock { $0.append(chat.rawValue) }
    return refusal
  }

  func isConnected(to host: HelperHost) async -> Bool { true }

  func sendMessage(_ request: SendMessageRequest) async throws -> SentMessage {
    throw record(request.chat)
  }
  func sendMultipart(_ request: SendMultipartRequest) async throws -> SentMessage {
    throw record(request.chat)
  }
  func sendAttachment(_ request: SendAttachmentRequest) async throws -> SentMessage {
    throw record(request.chat)
  }
  func sendAppMessage(_ request: SendAppMessageRequest) async throws -> SentMessage {
    throw record(request.chat)
  }
  func react(_ request: ReactionRequest) async throws -> SentMessage { throw record(request.chat) }
  func sendSticker(_ request: SendStickerRequest) async throws -> SentMessage {
    throw record(request.chat)
  }
  func editMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int, newText: String,
    formatting: [FormattedRange], backwardCompatibilityText: String
  ) async throws { throw refusal }
  func unsendMessage(_ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int) async throws {
    throw refusal
  }
  func deleteMessage(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    throw refusal
  }
  func notifyAnyways(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    throw refusal
  }
  func balloonBundleMediaPath(for guid: MessageGUID) async throws -> String? { throw refusal }
  func cancelScheduledMessage(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    throw refusal
  }
  func rescheduleMessage(_ guid: MessageGUID, in chat: ChatIdentifier, to date: Date)
    async throws
  { throw refusal }
  func editScheduledMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int, newText: String,
    formatting: [FormattedRange]
  ) async throws { throw refusal }
  func sendScheduledMessageNow(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    throw refusal
  }
  func createPoll(_ request: PollCreateRequest) async throws -> SentMessage {
    throw record(request.chat)
  }
  func votePoll(_ request: PollVoteRequest) async throws -> SentMessage {
    throw record(request.chat)
  }
  func updatePoll(_ request: PollUpdateRequest) async throws -> SentMessage {
    throw record(request.chat)
  }
}
