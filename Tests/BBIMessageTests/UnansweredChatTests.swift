//  UnansweredChatTests
//  What counts as an answer, and which chats are nobody's turn. The committed fixture's direct
//  chat ends on a message from the other person, and its group on two from this account.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBIMessageModel
import BBPersistence
import BBTestSupport
import Foundation
import GRDB
import Testing

@testable import BBIMessage

@Suite("Unanswered chats", .removingChatDBCopies)
struct UnansweredChatTests {

  private static func message(_ number: Int) -> String {
    "11111111-0000-0000-0000-00000000000\(number)"
  }

  private func unanswered(
    _ side: UnansweredSide, before: String = "2024-06-02T00:00:00Z", groups: Bool = false,
    excluding: Set<Int64> = [], _ statements: String...
  ) async throws -> [String] {
    let path = try CommittedChatDB.copy()
    let writer = try DatabaseQueue(path: path.path)
    try await writer.write { db in for sql in statements { try db.execute(sql: sql) } }
    try writer.close()
    let database = try ReadOnlyDatabase(path: path.path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 14)
    return try await ChatDatabase(database: database, profile: profile).chatReads.unanswered(
      UnansweredQuery(
        waitingOn: side, since: try #require(ISO8601Timestamp.date(from: "2024-06-01T00:00:00Z")),
        before: try #require(ISO8601Timestamp.date(from: before)), includeGroups: groups,
        excluding: excluding, limit: 10))
  }

  /// Turns message 5, a reaction from the other person, into one from this account.
  private static let myReaction = "UPDATE message SET is_from_me = 1 WHERE ROWID = 5"

  private static let noReaction = "DELETE FROM message WHERE ROWID = 5"

  @Test("My reaction to their last message answers it; theirs does not")
  func reactions() async throws {
    #expect(try await unanswered(.me) == [Self.message(3)])
    #expect(try await unanswered(.me, Self.myReaction).isEmpty)
    // Taking a reaction back is not an answer.
    let removal = "UPDATE message SET associated_message_type = 3000 WHERE ROWID = 5"
    #expect(try await unanswered(.me, Self.myReaction, removal) == [Self.message(3)])
  }

  @Test("A reply that failed answered nobody")
  func failedReply() async throws {
    let reply = "UPDATE message SET is_from_me = 1 WHERE ROWID = 3"
    #expect(try await unanswered(.me, reply).isEmpty)
    // Their reaction, which came after it, answers it.
    #expect(try await unanswered(.them, reply).isEmpty)
    let failed = "UPDATE message SET error = 22 WHERE ROWID = 3"
    // The last message that got through is this account's earlier one.
    #expect(try await unanswered(.them, reply, Self.noReaction) == [Self.message(3)])
    #expect(try await unanswered(.them, reply, failed, Self.noReaction) == [Self.message(2)])
  }

  @Test("The answer is as of the end of the window, whatever is dated after it")
  func asOf() async throws {
    // 12:01:30: their message at 12:02 has not happened yet.
    #expect(try await unanswered(.them, before: "2024-06-01T12:01:30Z") == [Self.message(2)])
    #expect(try await unanswered(.me, before: "2024-06-01T12:01:30Z").isEmpty)
  }

  @Test("Groups only when asked for; archived and excluded chats never")
  func leftOut() async throws {
    #expect(try await unanswered(.them).isEmpty)
    #expect(try await unanswered(.them, groups: true) == [Self.message(7)])
    #expect(try await unanswered(.me, excluding: [1]).isEmpty)
    #expect(try await unanswered(.me, "UPDATE chat SET is_archived = 1").isEmpty)
  }

  @Test(
    "A sender nobody can reply to is left out",
    arguments: [
      ("12345", false), ("BANK", false), ("urn:biz:0000", false), ("2025550143", true),
      ("someone@example.com", true),
    ])
  func senders(identifier: String, listed: Bool) async throws {
    let found = try await unanswered(
      .me, "UPDATE chat SET chat_identifier = '\(identifier)' WHERE ROWID = 1")
    #expect(found.isEmpty != listed)
  }
}
