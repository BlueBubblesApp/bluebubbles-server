//  SchemaProfileReadTests
//  The read path against every macOS schema there is a dump of.
//
//  Apple changes chat.db with each release (82 message columns on Ventura, 88 on Sonoma,
//  94 on Sequoia) and `SchemaProfile` exists so capability follows the COLUMNS PRESENT
//  rather than the OS version. That design was tested one layer up, against synthetic column
//  sets handed to the serializer, and one layer down not at all: every other chat.db test in
//  this suite runs against `ChatDatabaseFixture`, a single hand-written modern schema.
//
//  The untested middle was the part that actually breaks. `SchemaProfile.detect` inspects
//  real columns and `select(_:)` builds SQL from them; a SELECT naming a column a release
//  does not have fails inside SQLite, long before a serializer sees anything, and no test
//  would have caught it.
//
//  The databases are real Apple schemas from the dumps in docs/database/samples: the committed
//  fixtures, and two releases below the floor built from their dumps, which are the only
//  schemas that lack a column the serializer gates on. Which, why, and how to add a release
//  are `Profile.all` in `SchemaProfileMatrix.swift`. What breaks will be a SELECT.

import BBIMessage
import BBPersistence
import BBSerialization
import BBTestSupport
import Foundation
import Testing

@Suite("Read path across macOS schemas", .removingChatDBCopies)
struct SchemaProfileReadTests {

  /// Capability is derived, not declared.
  ///
  /// Asserted against the database's OWN columns rather than against a table of expected
  /// answers per release: a hardcoded list would be a second description of the schema that
  /// could disagree with the first, which is the failure `SchemaProfile` exists to avoid.
  @Test("Detected capabilities follow the columns actually present", arguments: Profile.all)
  func capabilitiesFollowColumns(_ profile: Profile) async throws {
    let database = try profile.open()

    let columns = try await database.columns(of: "message")
    let detected = try await profile.detect(in: database)

    #expect(detected.supportsEditedMessages == columns.contains("date_edited"))
    #expect(detected.supportsMessageParts == columns.contains("part_count"))
    #expect(detected.supportsQuietDelivery == columns.contains("was_delivered_quietly"))
    #expect(detected.supportsPayloadData == columns.contains("payload_data"))
    #expect(detected.supportsScheduledMessages == columns.contains("schedule_state"))
    #expect(
      detected.supportsMessageSummaryInfo == columns.contains("message_summary_info"))
  }

  /// The regression this suite is really for.
  ///
  /// Every read the server performs, against every schema. A query that names a column the
  /// release does not have throws out of SQLite here rather than in front of a user whose
  /// Mac is a version behind.
  @Test("Every read query answers on every schema", arguments: Profile.all)
  func everyQueryAnswers(_ profile: Profile) async throws {
    let database = try profile.open()
    let detected = try await profile.detect(in: database)
    let repository = ChatDatabase(database: database, profile: detected)

    let messages = try await repository.messageReads.messages(
      MessageQuery(limit: 100))
    #expect(messages.count == Seeded.messages)
    #expect(try await repository.countReads.messageCount() == Seeded.messages)

    let chats = try await repository.chatReads.chats(archived: .included, limit: 100, offset: 0)
    #expect(chats.count == Seeded.chats)
    #expect(try await repository.countReads.chatCount(archived: .included) == Seeded.chats)

    let handles = try await repository.handleReads.handles(limit: 100, offset: 0)
    #expect(handles.count == Seeded.handles)

    // The relational reads, which join across tables whose columns also move.
    let first = try #require(messages.first)
    _ = try await repository.chatReads.chats(forMessageGUID: first.guid)
    _ = try await repository.attachmentReads.attachments(forMessageGUID: first.guid)
    _ = try await repository.messageReads.message(guid: first.guid)
    if let handleID = first.handleID {
      _ = try await repository.handleReads.handle(rowID: handleID)
    }

    let chat = try #require(chats.first)
    _ = try await repository.chatReads.participants(chatGUID: chat.guid)
    _ = try await repository.chatReads.chat(guid: chat.guid)
    _ = try await repository.countReads.chatCountsByService(archived: .included)

    let handle = try #require(handles.first)
    _ = try await repository.chatReads.chats(forHandleRowID: handle.rowID)
    _ = try await repository.handleReads.handle(address: handle.id)

    // Change detection reads on a different path from the listing, and is what runs
    // continuously in production.
    _ = try await repository.changeFeed.messageFingerprints(after: Date(timeIntervalSince1970: 0))
    _ = try await repository.countReads.updatedMessageCount(
      MessageQuery(after: Date(timeIntervalSince1970: 0)))
    _ = try await repository.chatReads.iMessageAccount()
  }

  /// Ties the read path to the wire: a row that loads but cannot be serialized is no more
  /// use than one that does not load.
  @Test("Every message on every schema serializes", arguments: Profile.all)
  func everyMessageSerializes(_ profile: Profile) async throws {
    let database = try profile.open()
    let detected = try await profile.detect(in: database)
    let repository = ChatDatabase(database: database, profile: detected)
    let serializer = MessageSerializer()

    for row in try await repository.messageReads.messages(MessageQuery(limit: 100)) {
      let wire = serializer.serialize(row, context: MessageSerializer.Context())
      // Present on every release, so their absence means the projection broke rather
      // than that this schema lacks something.
      #expect(wire["guid"]?.stringValue == row.guid)
      #expect(wire["originalROWID"] != nil)
    }
  }

  /// Version-dependent fields are ABSENT on releases without the column, not null: the
  /// invariant `SchemaGatingTests` pins against synthetic column sets, checked here
  /// against the real schemas.
  @Test("Scheduled-message fields appear only where the column exists", arguments: Profile.all)
  func versionDependentFieldsFollowTheSchema(_ profile: Profile) async throws {
    let database = try profile.open()

    let columns = try await database.columns(of: "message")
    let detected = try await profile.detect(in: database)
    #expect(detected.supportsScheduledMessages == columns.contains("schedule_state"))

    // Sequoia added it and every release since kept it; Sonoma and older do not have it. If
    // a future regeneration makes every profile alike, this suite has stopped discriminating
    // and should be told so.
    if ["sequoia", "tahoe", "golden-gate"].contains(profile.name) {
      #expect(detected.supportsScheduledMessages)
    } else {
      #expect(!detected.supportsScheduledMessages)
    }
  }
}
