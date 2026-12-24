//  SendHydrationTests
//  A send answers with the MESSAGE, and this is what proves it.
//
//  All three send routes answer the serialized row, as the reference does, rather than
//  `{guid, chatGuid, backend}` (identifiers). A client reads back the text, the date, the
//  handle and the chats of the message it has just sent, and the recorded fixture
//  (`Fixtures/http/post_api_v1_message_text-5baa61-200.json`) carries the full row. It is a
//  v1 shape the parity replay can never catch: sending routes are deny-listed, because the
//  harness drives a real server and the AppleScript backend needs no helper to put a message
//  in front of a person.
//
//  So the wait and the projection are tested here instead, over a real `chat.db`: the same
//  synthetic fixture `BBIMessageTests` owns. What is NOT tested here is the send itself; that
//  needs Messages.

import BBCore
import BBEvents
import BBIMessage
import BBPersistence
import BBPrivateAPIContract
import BBSerialization
import BBTestSupport
import Foundation
import GRDB
import Logging
import Testing

@testable import BBInterfaces

@Suite("Send hydration", .removingChatDBCopies)
struct SendHydrationTests {

  /// A real database, read-only, at a throwaway path.
  private func interface(events: EventBus? = nil) async throws -> MessageInterfaces {
    let path = try CommittedChatDB.copy()

    let database = try ReadOnlyDatabase(path: path.path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 14)
    return MessageInterfaces(
      subscription: .unenforced, chatDatabase: ChatDatabase(database: database, profile: profile),
      serializer: MessageSerializer(),
      staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender,
      events: events
    )
  }

  static let logger = Logger(label: "test.send-hydration")

  /// The GUID of a message the account sent, in the group chat.
  private static let sentGUID = "11111111-0000-0000-0000-000000000007"

  @Test("A Private API send answers with the row, its handle and its chats")
  func hydratesByGUID() async throws {
    let interface = try await interface()
    let message = try await interface.waits.awaitSentMessage(guid: Self.sentGUID)
    let hydrated = try #require(message, "the fixture row should be found on the first look")

    let json = interface.reader.serialize(
      MessageSender.SendOutcome(
        backend: .privateAPI, messageGUID: Self.sentGUID, message: hydrated
      )
    )

    #expect(json["guid"]?.stringValue == Self.sentGUID)
    #expect(json["text"]?.stringValue == "Actually, make it Sunday")
    #expect(json["isFromMe"]?.boolValue == true)
    // The keys a client reads back and could not get from an identifier.
    #expect(json["dateCreated"] != nil)
    #expect(json["chats"]?.arrayValue?.isEmpty == false)
    // `.full` is the reference's send config: the blob columns are parsed here even though
    // they are opt-in on the read routes.
    #expect(json.objectKeys.contains("attributedBody"))
    #expect(json.objectKeys.contains("messageSummaryInfo"))
    #expect(json.objectKeys.contains("payloadData"))
    // Participants are NOT loaded: the reference passes `loadChatParticipants: false`
    // because it just sent to that chat and the caller knows who is in it.
    #expect(json["chats"]?[0]?["participants"] == nil)
  }

  /// `tempGuid` is the client's own correlation token, echoed back, and only when it sent
  /// one. Emitting it as null would be an added key on every send from a client that does
  /// not use them.
  @Test("tempGuid is echoed when the client sent one, and absent when it did not")
  func echoesTempGUID() async throws {
    let interface = try await interface()
    let hydrated = try #require(try await interface.waits.awaitSentMessage(guid: Self.sentGUID))
    let outcome = MessageSender.SendOutcome(
      backend: .privateAPI, messageGUID: Self.sentGUID, message: hydrated
    )

    #expect(
      interface.reader.serialize(outcome, tempGUID: "TEMP-9")["tempGuid"]?.stringValue == "TEMP-9"
    )
    #expect(interface.reader.serialize(outcome)["tempGuid"] == nil)
  }

  /// The AppleScript path has no GUID, so it matches on what was sent and where.
  @Test("An AppleScript send is found by its chat, its text and the window")
  func hydratesByTextMatch() async throws {
    let interface = try await interface()
    let message = try await interface.waits.awaitSentMessage(
      inChat: "iMessage;+;chat000000000000000001",
      text: "Actually, make it Sunday",
      // The fixture's rows are older than any real send window, so the search has to
      // start before them. `hydrationWindowStart()` is what production uses.
      sentAfter: Date(timeIntervalSince1970: 0)
    )
    #expect(try #require(message).row.guid == Self.sentGUID)
  }

  /// The text match reads `universalText()`, not the `text` COLUMN.
  ///
  /// MEASURED against a live AppleScript send: Messages writes the row with `text` NULL and
  /// the words only in `attributedBody`, and leaves it that way. Matching the column meant
  /// this never matched at all: every AppleScript send waited out the full sixty seconds
  /// and answered with the identifier fallback instead of the message.
  ///
  /// No fixture could have caught it, because a fixture database has `text` populated. So
  /// the row is emptied here first, which is the state a real send is read in.
  @Test("An AppleScript send is found when text lives only in attributedBody")
  func hydratesWhenTextColumnIsNull() async throws {
    // Writer first, and WAL; see `CommittedChatDB.walCopy`. Two connections to a rollback-journal
    // copy is what made this suite fail intermittently with "SQLite error 10: disk I/O error".
    let (path, writer) = try CommittedChatDB.walCopy()

    // The attributed body for "Actually, make it Sunday", and no `text`. Written through a
    // second connection because that is how Messages does it.
    // `NSArchiver` is the only writer for this format; see `AttributedBodyTests`, which
    // builds its inputs the same way.
    let body = NSArchiver.archivedData(
      withRootObject: NSMutableAttributedString(string: "Actually, make it Sunday")
    )
    try await writer.write { db in
      try db.execute(
        sql: "UPDATE message SET text = NULL, attributedBody = ? WHERE guid = ?",
        arguments: [body, Self.sentGUID])
    }

    let database = try ReadOnlyDatabase(path: path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 14)
    let interface = MessageInterfaces(
      subscription: .unenforced, chatDatabase: ChatDatabase(database: database, profile: profile),
      serializer: MessageSerializer(),
      staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender
    )

    let message = try await interface.waits.awaitSentMessage(
      inChat: "iMessage;+;chat000000000000000001",
      text: "Actually, make it Sunday",
      sentAfter: Date(timeIntervalSince1970: 0),
      policy: .init(initialDelay: .milliseconds(1), multiplier: 1, limit: .milliseconds(20))
    )
    #expect(try #require(message).row.guid == Self.sentGUID)
  }

  /// And it survives the GUID being spelled differently from the row.
  ///
  /// This is tenet 3 reaching the send path: AppleScript reports whichever candidate
  /// resolved, macOS 26 rewrote every prefix to `any`, and the row in `chat.db` may carry
  /// either. A lookup that compared the GUID with `=` would find nothing and silently
  /// degrade every AppleScript send to the identifier fallback: a failure that looks like
  /// a slow database rather than like a bug. `ChatDatabase` expands through
  /// `ChatGUID.matchPlan()`; this pins that the send path inherits it.
  @Test("An AppleScript send is found when the chat GUID is spelled differently")
  func hydratesAcrossGUIDSpellings() async throws {
    let interface = try await interface()
    let message = try await interface.waits.awaitSentMessage(
      inChat: "any;+;chat000000000000000001",
      text: "Actually, make it Sunday",
      sentAfter: Date(timeIntervalSince1970: 0)
    )
    #expect(try #require(message).row.guid == Self.sentGUID)
  }

  /// The wait is for the row AND its chat join, which do not arrive together.
  ///
  /// MEASURED against a live send: Messages writes the `message` row first and joins it to
  /// the chat a moment later, so a wait that stopped at "the row exists" answered with
  /// `chats: []`, and a client reads that to place the message it just sent. Invisible to
  /// every fixture, because a fixture database has its joins already written; reproduced
  /// here by removing the join and putting it back late.
  @Test("A send waits for the chat join, not just for the row")
  func waitsForTheChatJoin() async throws {
    let (interface, writer) = try await Self.writableInterface()

    let join = try await writer.write { db -> Int64 in
      let id = try #require(
        try Int64.fetchOne(
          db,
          sql: "SELECT chat_id FROM chat_message_join WHERE message_id = "
            + "(SELECT ROWID FROM message WHERE guid = ?)",
          arguments: [Self.sentGUID]))
      try db.execute(
        sql: "DELETE FROM chat_message_join WHERE message_id = "
          + "(SELECT ROWID FROM message WHERE guid = ?)", arguments: [Self.sentGUID])
      return id
    }

    // Put it back while the poll is running, as Messages would.
    //
    // Held rather than detached-and-forgotten, and NOT wrapped in `try?`. The write can fail
    // (SQLite is being read by the poll on the same file) and swallowing that turned a
    // failed insert into a full-limit timeout whose message said "answered before the join",
    // which is a true statement about a completely different cause. Awaited below so a write
    // that failed fails this test as itself.
    let rejoin = Task {
      try await Task.sleep(for: .milliseconds(300))
      try await writer.write { db in
        try db.execute(
          sql: "INSERT INTO chat_message_join (chat_id, message_id, message_date) SELECT ?, "
            + "ROWID, date FROM message WHERE guid = ?",
          arguments: [join, Self.sentGUID])
      }
    }

    // An explicit policy rather than the sixty-second default that every sibling overrides.
    // Two things it buys, and the first is the correctness one:
    //
    //   - A 50ms first attempt lands well before the 300ms re-insert, so the poll is
    //     GUARANTEED to see the un-joined row at least once. That is the property under
    //     test, and the 250ms default left barely 50ms of margin for it.
    //   - Five seconds is ample for a 300ms insert under any load this suite creates, and
    //     caps what a genuine regression costs at five seconds rather than a minute.
    let message = try await interface.waits.awaitSentMessage(
      guid: Self.sentGUID,
      policy: .init(initialDelay: .milliseconds(50), multiplier: 1.5, limit: .seconds(5))
    )
    // Before the assertion: if the insert threw, say so, rather than reporting the timeout
    // it caused.
    try await rejoin.value

    #expect(try #require(message).relations.chats.isEmpty == false, "answered before the join")
  }

  /// And if the join never comes, the row is answered anyway.
  ///
  /// A message with no chats is a worse answer than one with them and a far better answer
  /// than none: the send happened either way, and reporting a failure invites a duplicate.
  @Test("A join that never arrives still answers with the row")
  func fallsBackToTheUnjoinedRow() async throws {
    let (interface, writer) = try await Self.writableInterface()

    try await writer.write { db in
      try db.execute(
        sql: "DELETE FROM chat_message_join WHERE message_id = "
          + "(SELECT ROWID FROM message WHERE guid = ?)", arguments: [Self.sentGUID])
    }

    let message = try await interface.waits.awaitSentMessage(
      guid: Self.sentGUID,
      policy: .init(initialDelay: .milliseconds(1), multiplier: 1, limit: .milliseconds(20))
    )
    let hydrated = try #require(message, "a timed-out join must not lose the row")
    #expect(hydrated.row.guid == Self.sentGUID)
    #expect(hydrated.relations.chats.isEmpty)
  }

  /// A copy of the fixture that a second connection can write to, the way Messages does.
  static func writableInterface() async throws -> (MessageInterfaces, DatabaseQueue) {
    // Writer first, and WAL; see `CommittedChatDB.walCopy`.
    let (path, writer) = try CommittedChatDB.walCopy()

    let database = try ReadOnlyDatabase(path: path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 14)
    return (
      MessageInterfaces(
        subscription: .unenforced, chatDatabase: ChatDatabase(database: database, profile: profile),
        serializer: MessageSerializer(),
        staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender
      ),
      writer
    )
  }

  /// A wait that finds nothing returns nil rather than throwing, and the send still answers
  /// 200. Reporting a failure for a row that was merely slow is how a client is talked into
  /// sending the same message twice.
  @Test("A row that never arrives times out to nil, not to an error")
  func timesOutToNil() async throws {
    let interface = try await interface()
    let policy = SentMessages.SendHydrationPolicy(
      initialDelay: .milliseconds(1), multiplier: 1, limit: .milliseconds(5)
    )
    let message = try await interface.waits.awaitSentMessage(
      guid: "00000000-0000-0000-0000-00000000dead", policy: policy
    )
    #expect(message == nil)

    let json = interface.reader.serialize(
      MessageSender.SendOutcome(
        backend: .privateAPI, messageGUID: "00000000-0000-0000-0000-00000000dead"
      )
    )
    #expect(json.objectKeys == ["guid"])
  }

  /// A read that FAILS after the send is answered like a timeout, and promptly.
  ///
  /// The send has already been accepted by Messages when this runs, so a throw here became a
  /// 500 for a message that is on its way, and a client shown a failed send offers to send it
  /// again. The empty fixture's profile declares no columns, so every read throws, which is
  /// the state a database this request cannot read is in. The standard policy, on purpose: a
  /// wait that retried a broken database would hold the client for its full minute.
  @Test("A read that fails after the send answers nil at once, not an error")
  func readFailureIsNotAnError() async throws {
    let interface = MessageInterfaces(
      subscription: .unenforced, chatDatabase: try InterfaceFixtures.chatDatabase(),
      serializer: InterfaceFixtures.serializer,
      staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender
    )
    let started = ContinuousClock.now

    let byGUID = try await interface.waits.awaitSentMessage(guid: Self.sentGUID)
    let byText = try await interface.waits.awaitSentMessage(
      inChat: "iMessage;+;chat000000000000000001", text: "BB test read-back",
      sentAfter: Date(timeIntervalSince1970: 0))
    let newest = try await interface.waits.awaitNewestSentMessage(
      inChat: "iMessage;+;chat000000000000000001", sentAfter: Date(timeIntervalSince1970: 0))

    #expect(byGUID == nil)
    #expect(byText == nil)
    #expect(newest == nil)
    #expect(ContinuousClock.now - started < .seconds(10), "a failed read was retried")
  }

  /// Messages can accept a send and then fail it. The reference reports that as a 500
  /// carrying the message, which is how a client shows a red mark against what it just sent;
  /// a 200 would tell it the send worked.
  @Test("A row with a non-zero error is a failed send")
  func detectsFailedSend() async throws {
    let interface = try await interface()
    let hydrated = try #require(try await interface.waits.awaitSentMessage(guid: Self.sentGUID))
    #expect(
      !MessageReader.sendFailed(
        MessageSender.SendOutcome(backend: .privateAPI, message: hydrated)
      ))
    // Nothing to hydrate cannot be a failure: the row is what records one.
    #expect(
      !MessageReader.sendFailed(
        MessageSender.SendOutcome(backend: .appleScript, chatGUID: "iMessage;-;x")
      ))
  }

  // MARK: - The message match

  /// A bus with one socket-shaped and one push-shaped recorder on it.
  private func recordingBus() async -> (EventBus, socket: RecordingSink, push: RecordingSink) {
    let bus = EventBus()
    let socket = RecordingSink(id: .socket, projection: .full)
    let push = RecordingSink(id: .push, projection: .notification)
    await bus.register(socket)
    await bus.register(push)
    return (bus, socket, push)
  }

  /// The failure: the chat.db watcher's plain `new-message` reached the client before
  /// the HTTP reply, carried no `tempGuid`, and the client drew the message twice. The
  /// reference emits the matched row as a second `new-message` WITH `tempGuid`.
  @Test("A send with a tempGuid publishes its row as new-message carrying it, on every sink")
  func announcesTheMatch() async throws {
    let (bus, socket, push) = await recordingBus()
    let interface = try await interface(events: bus)
    let hydrated = try #require(try await interface.waits.awaitSentMessage(guid: Self.sentGUID))

    await SentMessages(reader: interface.reader, events: bus, logger: Self.logger).announceMatch(
      MessageSender.SendOutcome(
        backend: .privateAPI, messageGUID: Self.sentGUID, message: hydrated),
      tempGUID: "TEMP-9")
    await bus.settle()

    #expect(await socket.names() == [.newMessage])
    #expect(await push.names() == [.newMessage])
    for payload in await socket.payloads + push.payloads {
      #expect(payload["tempGuid"]?.stringValue == "TEMP-9")
      #expect(payload["guid"]?.stringValue == Self.sentGUID)
      // The client finds the conversation from the chat; without it the match is dropped.
      #expect(payload["chats"]?.arrayValue?.isEmpty == false)
    }
    // The reference's match config: no participants on the notification shape.
    #expect(await push.payloads.first?["chats"]?[0]?["participants"] == nil)
  }

  @Test("Nothing is published for a send with no tempGuid, or with no row to publish")
  func noMatchWithoutTempGUIDOrRow() async throws {
    let (bus, socket, _) = await recordingBus()
    let interface = try await interface(events: bus)
    let hydrated = try #require(try await interface.waits.awaitSentMessage(guid: Self.sentGUID))

    await SentMessages(reader: interface.reader, events: bus, logger: Self.logger).announceMatch(
      MessageSender.SendOutcome(backend: .privateAPI, message: hydrated), tempGUID: nil)
    await SentMessages(reader: interface.reader, events: bus, logger: Self.logger).announceMatch(
      MessageSender.SendOutcome(backend: .privateAPI, message: hydrated), tempGUID: "")
    // Hydration timed out: the reply still carries the identifiers, and there is no row to
    // announce.
    await SentMessages(reader: interface.reader, events: bus, logger: Self.logger).announceMatch(
      MessageSender.SendOutcome(backend: .privateAPI, messageGUID: Self.sentGUID),
      tempGUID: "TEMP-10")
    await bus.settle()

    #expect(await socket.names().isEmpty)
  }

  @Test("A sticker sent with a tempGuid publishes its own row as new-message carrying it")
  func stickerAnnouncesTheMatch() async throws {
    let (bus, socket, _) = await recordingBus()
    let path = try CommittedChatDB.copy()
    let database = try ReadOnlyDatabase(path: path.path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 14)

    // The helper "writes" a row the fixture already has, and names the copy it was handed
    // so the test can take it back out of Messages' container.
    let staged = StagedPath()
    var helper = FailingPrivateAPI()
    helper.onSendSticker = { request in
      await staged.record(request.filePath)
      return SentMessage(guid: MessageGUID(Self.sentGUID), chat: request.chat, sentAt: Date())
    }
    let interface = MessageInterfaces(
      subscription: .unenforced, chatDatabase: ChatDatabase(database: database, profile: profile),
      serializer: MessageSerializer(),
      privateAPI: helper,
      staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender,
      events: bus
    )
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-sticker-match-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let image = directory.appendingPathComponent("sticker.png")
    try Data("BB test".utf8).write(to: image)

    func send(tempGUID: String?) async throws {
      _ = try await interface.sender.sendSticker(
        .init(
          chatGUID: "any;-;someone@example.com", filePath: image.path,
          targetGUID: Self.sentGUID, tempGUID: tempGUID))
      if let copy = await staged.path { try? FileManager.default.removeItem(atPath: copy) }
    }

    // Without one there is nothing for a client to match, and nothing is published.
    try await send(tempGUID: nil)
    await bus.settle()
    #expect(await socket.names().isEmpty)

    try await send(tempGUID: "TEMP-12")
    await bus.settle()
    #expect(await socket.names() == [.newMessage])
    #expect(await socket.payloads.first?["tempGuid"]?.stringValue == "TEMP-12")
    #expect(await socket.payloads.first?["guid"]?.stringValue == Self.sentGUID)
  }

  /// The path the helper was handed, which is the staged copy.
  private actor StagedPath {
    private(set) var path: String?
    func record(_ path: String) { self.path = path }
  }

  @Test("An attachment promoted to multipart keeps its tempGuid")
  func promotionKeepsTempGUID() {
    let request = MessageSender.SendAttachmentRequest(
      chatGUID: "any;-;someone@example.com", filePath: "/tmp/file.png",
      replyToGUID: "00000000-0000-0000-0000-000000000001", tempGUID: "TEMP-11")
    #expect(request.asMultipart.tempGUID == "TEMP-11")
  }
}

extension MessageInterfaces {
  /// The wait every sending member holds, over this family's reader, announcing nothing.
  fileprivate var waits: SentMessages {
    SentMessages(reader: reader, events: nil, logger: SendHydrationTests.logger)
  }
}
