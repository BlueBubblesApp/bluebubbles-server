//  SendLaterInterface
//  Apple's Send Later: what is scheduled, and changing it before it goes out.
//
//  Scheduling a message is a text send with a date (`MessageSender.sendText`); everything
//  after that is here. Every operation, and the route table's `.sendLater` gate, meets the one
//  gate `requireSendLaterSupported`, so the refusal is the same sentence on every route and in
//  the app.

import BBCore
import BBIMessage
import BBPrivateAPICatalog
import BBPrivateAPIContract
import Foundation
import Logging

package struct SendLaterInterface: MessagesBackedInterface {

  /// The roles this interface calls, and no more.
  package typealias Helper = any PrivateAPIConnection & ScheduledMessaging

  /// The helper, reachable only inside `withMessages`; see `MessagesDoor`.
  let door: MessagesDoor<Helper>
  private let reader: MessageReader
  /// The macOS this server is running on; see `MessageSender`.
  private let osMajorVersion: Int

  package init(
    reader: MessageReader,
    privateAPI: Helper?,
    osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
    logger: Logger = Logger(label: "bluebubbles.interface.message")
  ) {
    self.door = MessagesDoor(privateAPI, logger: logger)
    self.reader = reader
    self.osMajorVersion = osMajorVersion
  }

  /// What Send Later is still holding, soonest first, hydrated like any listing so a client
  /// can show them in the transcript. `dateCreated` on each is the DELIVERY time.
  package func pendingScheduledMessages(
    chatGUID: String? = nil, query: MessageReader.Query = MessageReader.Query()
  ) async throws -> [MessageReader.MessageProjection] {
    // The same gate as every Send Later write: on macOS 14 the columns this query names do
    // not exist. Refused rather than answered with an empty list, and the distinction is what
    // a client shows: empty means "nothing scheduled", and the truth here is "this Mac cannot
    // schedule anything".
    try await requireSendLaterSupported()
    let rows = try await reader.messageReads.pendingScheduledMessages(chatGUID: chatGUID)
    return try await reader.project(rows, query: query)
  }

  // MARK: - Send Later

  /// Send Later's one gate: every Send Later operation, read or write, calls this, and so
  /// does the route table's `.sendLater` gate, so the refusal is the same sentence on every
  /// route and in the app.
  ///
  /// Two halves, because the feature needs both. The running system has to be able to
  /// SCHEDULE: macOS 15 is where `scheduleType`/`scheduleState` appeared on `IMMessage`, and
  /// the helper refuses below that too, on the selector, but a version answer is clearer than
  /// a "selector missing" one. And `chat.db` has to be able to RECORD one: the
  /// `schedule_type`/`schedule_state` columns are Sequoia's, and a query naming them on the
  /// Sonoma floor fails with SQLite's "no such column" and a 500. On a real Mac the two agree;
  /// they are checked together so neither can be skipped by a route that remembers one.
  ///
  /// A 400 rather than an empty answer or a 403: nothing is switched off and nothing can be
  /// switched on; this Mac cannot do it.
  package func requireSendLaterSupported() async throws {
    try Self.checkSendLaterSupported(
      majorVersion: osMajorVersion, schemaRecordsSchedules: reader.recordsSchedules,
      reported: await door.reported(.sendLater))
  }

  /// `requireSendLaterSupported`, with both halves given, so each can be tested for either
  /// answer whatever this Mac runs. `reported` is what the helper found; see
  /// `MessagesDoor.reported(_:)`.
  static func checkSendLaterSupported(
    majorVersion: Int, schemaRecordsSchedules: Bool, reported: Bool? = nil
  ) throws {
    guard
      PrivateAPICapability.sendLater.isAvailable(onMajorVersion: majorVersion, reported: reported),
      schemaRecordsSchedules
    else {
      throw InterfaceError.invalidRequest(
        "Send Later is only supported on macOS Sequoia (15) and newer"
      )
    }
  }

  /// Send Later's one sanity rule about the date. A date in the past would be delivered
  /// immediately by Messages, which is the opposite of what the caller asked for, so it is
  /// refused: the one minute of slack absorbs clock skew between a client and this Mac.
  static func checkScheduledDate(_ date: Date, now: Date = Date()) throws {
    guard date.timeIntervalSince(now) > -60 else {
      throw InterfaceError.invalidRequest("`scheduledFor` must be in the future")
    }
  }

  /// Cancels a scheduled message before Messages delivers it.
  ///
  /// The chat is required for the same reason every other message action requires it: an
  /// `IMMessageItem` fetched by GUID reports no chat identifier.
  package func cancelScheduledMessage(chatGUID: String, messageGUID: String) async throws {
    try requireHelper(for: "Send Later")
    try await requireSendLaterSupported()
    try await reader.requireMessage(messageGUID)
    try await withMessages(for: "Send Later") { api in
      try await api.cancelScheduledMessage(
        MessageGUID(messageGUID), in: ChatIdentifier(chatGUID))
    }
  }

  /// Moves a scheduled message to a new delivery time. Same rules as scheduling one.
  package func rescheduleMessage(chatGUID: String, messageGUID: String, to date: Date) async throws
  {
    try requireHelper(for: "Send Later")
    try await requireSendLaterSupported()
    try Self.checkScheduledDate(date)
    try await reader.requireMessage(messageGUID)
    try await withMessages(for: "Send Later") { api in
      try await api.rescheduleMessage(
        MessageGUID(messageGUID), in: ChatIdentifier(chatGUID), to: date)
    }
  }

  /// Rewrites a scheduled message's text before it is sent. Nothing is delivered until its
  /// time, so this leaves no edit history; unlike `edit`, which amends a sent message.
  package func editScheduledMessage(
    chatGUID: String, messageGUID: String, partIndex: Int = 0, newText: String
  ) async throws {
    try requireHelper(for: "Send Later")
    try await requireSendLaterSupported()
    guard !newText.isEmpty else {
      throw InterfaceError.invalidRequest("`message` must not be empty")
    }
    try await reader.requireMessage(messageGUID)
    try await withMessages(for: "Send Later") { api in
      try await api.editScheduledMessage(
        MessageGUID(messageGUID), in: ChatIdentifier(chatGUID), partIndex: partIndex,
        newText: newText)
    }
  }

  /// Releases a scheduled message now. The row stops being pending and is delivered.
  package func sendScheduledMessageNow(chatGUID: String, messageGUID: String) async throws {
    try requireHelper(for: "Send Later")
    try await requireSendLaterSupported()
    try await reader.requireMessage(messageGUID)
    try await withMessages(for: "Send Later") { api in
      try await api.sendScheduledMessageNow(
        MessageGUID(messageGUID), in: ChatIdentifier(chatGUID))
    }
  }
}
