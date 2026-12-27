//  SendLaterConfirmationTests
//  A change to a Send Later message is answered from `chat.db`, not from the helper's word.
//
//  IMCore's calls return nothing, and Apple's servers can refuse a change after they return.
//  A route that answered "done" then would tell someone a message was stopped, moved or
//  corrected while it was still due to go out as it was. The helper here writes to the row what
//  Messages was seen to write, for a change Apple took and for one it refused.

import BBCore
import BBIMessage
import BBIMessageModel
import BBInterfaces
import BBPersistence
import BBPrivateAPIContract
import BBSerialization
import BBTestSupport
import Foundation
import GRDB
import Testing

@Suite("Send Later confirmation", .removingChatDBCopies)
struct SendLaterConfirmationTests {

  private static let chat = "iMessage;-;+12025550143"
  private static let message = MessageEventFixture.outgoingGUID

  /// When the message is due before any change: ahead of now, as a request must be, and whole
  /// milliseconds, as a client states it.
  private static let due = Date(
    epochMilliseconds: Double(Date().addingTimeInterval(7200).epochMilliseconds))

  /// What Messages does to the row when asked for a change. An edit moves `date_edited` and a
  /// reschedule moves `date` alone.
  enum Effect: String, CaseIterable {
    case none
    case deleted = "DELETE FROM message WHERE guid = :guid"
    case accepted =
      "UPDATE message SET date_edited = 200, is_sent = 1, message_summary_info = :ok WHERE guid = :guid"
    case refused =
      "UPDATE message SET date_edited = 200, is_sent = 1, message_summary_info = :failed WHERE guid = :guid"
    /// Written, with Apple still to answer, over a row whose LAST change was refused.
    case inFlight =
      "UPDATE message SET date_edited = 200, is_sent = 0, message_summary_info = :failed WHERE guid = :guid"
    /// An edit's first write: it looks finished, and only the history says it is not.
    case written =
      "UPDATE message SET date_edited = 200, is_sent = 1, message_summary_info = :history WHERE guid = :guid"
    case moved =
      "UPDATE message SET date = date + 60000000000, is_sent = 1, message_summary_info = :ok WHERE guid = :guid"
    case moveRefused =
      "UPDATE message SET date = date + 60000000000, is_sent = 1, message_summary_info = :failed WHERE guid = :guid"
    case moveInFlight =
      "UPDATE message SET date = date + 60000000000, is_sent = 0, message_summary_info = :failed WHERE guid = :guid"
    /// Taken, over the history of an earlier edit.
    case movedWithHistory =
      "UPDATE message SET date = date + 60000000000, is_sent = 1, message_summary_info = :history WHERE guid = :guid"
    /// Asked for the time it already has, over a row whose LAST change was refused.
    case stillRefused = "UPDATE message SET message_summary_info = :failed WHERE guid = :guid"
    case sent =
      "UPDATE message SET schedule_type = 0, schedule_state = 0, is_sent = 1 WHERE guid = :guid"
    case sendFailed =
      "UPDATE message SET schedule_type = 0, schedule_state = 0, is_sent = 0, error = 22 WHERE guid = :guid"
    case releasedUnanswered =
      "UPDATE message SET schedule_type = 0, schedule_state = 0, is_sent = 0 WHERE guid = :guid"
  }

  private func interface(
    _ effect: Effect, type: Int = 2, state: Int = 2
  ) async throws -> (SendLaterInterface, ChatDatabase) {
    let path = try CommittedChatDB.copy(.sequoia)
    try await DatabaseQueue(path: path.path).write { db in
      try db.execute(
        sql: """
          UPDATE message SET schedule_type = ?, schedule_state = ?, is_sent = 1, error = 0,
            date_edited = 100, date = ? WHERE guid = ?
          """,
        arguments: [
          type, state, AppleTimestamp.from(Self.due, unit: .nanoseconds).rawValue, Self.message,
        ])
    }
    let database = try ReadOnlyDatabase(path: path.path)
    let repository = ChatDatabase(
      database: database,
      profile: try await SchemaProfile.detect(in: database, osMajorVersion: 15))
    let interface = SendLaterInterface(
      subscription: .unenforced,
      reader: MessageReader(chatDatabase: repository, serializer: MessageSerializer()),
      privateAPI: SchedulingHelper(path: path.path, effect: effect), osMajorVersion: 15,
      confirmation: .every(.milliseconds(1), attempts: 3))
    return (interface, repository)
  }

  /// The `data.reason` of the refusal, or nil when the change was answered as done.
  private func reason(_ change: () async throws -> Void) async throws -> String? {
    do {
      try await change()
      return nil
    } catch InterfaceError.declined(_, let reason) {
      return reason
    }
  }

  @Test(
    "A cancel is done when the row is gone, and refused while it is there",
    arguments: [(Effect.deleted, nil), (.none, "not_canceled")])
  func cancel(effect: Effect, expected: String?) async throws {
    let (interface, repository) = try await interface(effect)
    let reason = try await reason {
      try await interface.cancelScheduledMessage(chatGUID: Self.chat, messageGUID: Self.message)
    }
    #expect(reason == expected)
    let row = try await repository.messageReads.message(guid: Self.message)
    #expect((row == nil) == (expected == nil))
  }

  @Test(
    "An edit is done only when Apple took it",
    arguments: [
      (Effect.accepted, nil), (.refused, "not_updated"), (.inFlight, "not_updated"),
      (.written, "not_updated"), (.none, "not_updated"),
    ])
  func edit(effect: Effect, expected: String?) async throws {
    let (interface, _) = try await interface(effect)
    let reason = try await reason {
      try await interface.editScheduledMessage(
        chatGUID: Self.chat, messageGUID: Self.message, newText: "new")
    }
    #expect(reason == expected)
  }

  @Test(
    "A reschedule is done only when Apple took it",
    arguments: [
      (Effect.moved, nil), (.movedWithHistory, nil), (.moveRefused, "not_updated"),
      (.moveInFlight, "not_updated"), (.accepted, "not_updated"), (.none, "not_updated"),
    ])
  func reschedule(effect: Effect, expected: String?) async throws {
    let (interface, _) = try await interface(effect)
    let reason = try await reason {
      try await interface.rescheduleMessage(
        chatGUID: Self.chat, messageGUID: Self.message, to: Date().addingTimeInterval(3600))
    }
    #expect(reason == expected)
  }

  @Test(
    "A reschedule to the time it already has is done, unless its last change was refused",
    arguments: [(Effect.none, nil), (.stillRefused, "not_updated")])
  func rescheduleToSameTime(effect: Effect, expected: String?) async throws {
    let (interface, _) = try await interface(effect)
    let reason = try await reason {
      try await interface.rescheduleMessage(
        chatGUID: Self.chat, messageGUID: Self.message, to: Self.due)
    }
    #expect(reason == expected)
  }

  @Test(
    "A send-now that failed is refused, and one released without an answer is not",
    arguments: [
      (Effect.sent, nil), (.sendFailed, "not_sent"), (.releasedUnanswered, nil),
      (.none, "still_scheduled"),
    ])
  func sendNow(effect: Effect, expected: String?) async throws {
    let (interface, _) = try await interface(effect)
    let reason = try await reason {
      try await interface.sendScheduledMessageNow(chatGUID: Self.chat, messageGUID: Self.message)
    }
    #expect(reason == expected)
  }

  @Test(
    "A message not due to go out is refused before Messages is asked",
    arguments: [(0, 0), (2, 4)])
  func notPending(type: Int, state: Int) async throws {
    let (interface, repository) = try await interface(.deleted, type: type, state: state)
    let chat = Self.chat
    let guid = Self.message
    let changes: [() async throws -> Void] = [
      { try await interface.cancelScheduledMessage(chatGUID: chat, messageGUID: guid) },
      { try await interface.sendScheduledMessageNow(chatGUID: chat, messageGUID: guid) },
      {
        try await interface.editScheduledMessage(
          chatGUID: chat, messageGUID: guid, newText: "new")
      },
      {
        try await interface.rescheduleMessage(
          chatGUID: chat, messageGUID: guid, to: Date().addingTimeInterval(3600))
      },
    ]
    for change in changes {
      do {
        try await change()
        Issue.record("a message that is not due to go out was changed")
      } catch InterfaceError.invalidRequest {}
    }
    #expect(try await repository.messageReads.message(guid: guid) != nil)
  }
}

/// Answers every change without complaint, as IMCore does, and writes what Messages would.
private struct SchedulingHelper: PrivateAPIConnection, ScheduledMessaging {
  let path: String
  let effect: SendLaterConfirmationTests.Effect

  func isConnected(to host: HelperHost) async -> Bool { true }

  private func apply(_ guid: MessageGUID) async throws {
    guard effect != .none else { return }
    var arguments: [String: (any DatabaseValueConvertible)?] = ["guid": guid.rawValue]
    if effect.rawValue.contains(":ok") { arguments["ok"] = try Self.summary(failedParts: []) }
    if effect.rawValue.contains(":history") {
      arguments["history"] = try Self.summary(failedParts: [], history: true)
    }
    if effect.rawValue.contains(":failed") {
      arguments["failed"] = try Self.summary(failedParts: [0], history: true)
    }
    let bound = StatementArguments(arguments)
    try await DatabaseQueue(path: path).write { [effect] db in
      try db.execute(sql: effect.rawValue, arguments: bound)
    }
  }

  private static func summary(failedParts: [Int], history: Bool = false) throws -> Data {
    var summary: [String: Any] = ["ust": true, "edfp": failedParts]
    if history { summary["ec"] = ["0": [[String: Any]]()] }
    return try PropertyListSerialization.data(
      fromPropertyList: summary, format: .binary, options: 0)
  }

  func cancelScheduledMessage(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    try await apply(guid)
  }
  func rescheduleMessage(_ guid: MessageGUID, in chat: ChatIdentifier, to date: Date) async throws {
    try await apply(guid)
  }
  func sendScheduledMessageNow(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    try await apply(guid)
  }
  func editScheduledMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int, newText: String,
    formatting: [FormattedRange]
  ) async throws {
    try await apply(guid)
  }
}
