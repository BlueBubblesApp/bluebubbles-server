//  SendLaterInterface
//  Apple's Send Later: what is scheduled, and changing it before it goes out.
//
//  Scheduling a message is a text send with a date (`MessageSender.sendText`); everything
//  after that is here. Every operation, and the route table's `.sendLater` gate, meets the one
//  gate `requireSendLaterSupported`, so the refusal is the same sentence on every route and in
//  the app.

import BBCore
import BBIMessage
import BBIMessageModel
import BBLicenseModel
import BBPrivateAPICatalog
import BBPrivateAPIContract
import Foundation
import Logging

package struct SendLaterInterface: MessagesBackedInterface {

  /// The roles this interface calls, and no more.
  package typealias Helper = any PrivateAPIConnection & ScheduledMessaging

  let subscription: SubscriptionGate
  /// The helper, reachable only inside `withMessages`; see `MessagesDoor`.
  let door: MessagesDoor<Helper>
  let reader: MessageReader
  /// The macOS this server is running on; see `MessageSender`.
  private let osMajorVersion: Int
  let confirmation: RetrySchedule

  /// Fifteen seconds. Every change to a scheduled message is Apple's servers' to accept, so
  /// this waits on a network round trip rather than on a local write.
  package static let defaultConfirmation = RetrySchedule.every(
    .milliseconds(250), attempts: 60)

  /// - Parameter confirmation: how often, and how many times, a change looks for Apple's answer in
  ///   `chat.db`.
  package init(
    subscription: SubscriptionGate,
    reader: MessageReader,
    privateAPI: Helper?,
    osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
    confirmation: RetrySchedule = defaultConfirmation,
    logger: Logger = Logger(label: "bluebubbles.interface.message")
  ) {
    self.subscription = subscription
    self.door = MessagesDoor(privateAPI, logger: logger)
    self.reader = reader
    self.osMajorVersion = osMajorVersion
    self.confirmation = confirmation
  }

  /// What Send Later is still holding, soonest first, hydrated like any listing so a client
  /// can show them in the transcript. `dateCreated` on each is the DELIVERY time.
  package func pendingScheduledMessages(
    chatGUID: String? = nil, query: MessageReader.Query = MessageReader.Query()
  ) async throws -> [MessageReader.MessageProjection] {
    try await subscription.require(.sendLater)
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

  // MARK: - Changing one before it goes
  //
  // Every change is answered from `chat.db`, never on Messages' word: IMCore's calls return
  // nothing, and Apple's servers can refuse afterward (they do for a recipient not registered
  // for iMessage). Saying "done" then would tell someone a message was stopped or corrected
  // when it may still go out as it was.

  /// Cancels a scheduled message before Messages delivers it.
  ///
  /// The chat is required for the same reason every other message action requires it: an
  /// `IMMessageItem` fetched by GUID reports no chat identifier.
  ///
  /// Messages deletes the row once Apple agrees, so a row still there is a refusal.
  package func cancelScheduledMessage(chatGUID: String, messageGUID: String) async throws {
    try await subscription.require(.sendLater)
    try await requirePending(messageGUID)
    try await withMessages(for: "Send Later") { api in
      try await api.cancelScheduledMessage(
        MessageGUID(messageGUID), in: ChatIdentifier(chatGUID))
    }

    let gone = try await poll(confirmation) { [reader] _ -> Bool? in
      try await reader.messageReads.message(guid: messageGUID) == nil ? true : nil
    }
    guard gone != nil else {
      throw InterfaceError.declined(
        "Messages did not cancel the scheduled message, so it may still be sent. "
          + Self.refusalCauses,
        reason: "not_canceled")
    }
  }

  /// Moves a scheduled message to a new delivery time. Same rules as scheduling one.
  package func rescheduleMessage(chatGUID: String, messageGUID: String, to date: Date) async throws
  {
    try await subscription.require(.sendLater)
    let row = try await requirePending(messageGUID) { try Self.checkScheduledDate(date) }
    try await withMessages(for: "Send Later") { api in
      try await api.rescheduleMessage(
        MessageGUID(messageGUID), in: ChatIdentifier(chatGUID), to: date)
    }
    try await confirm(
      .time(to: date), of: row,
      otherwise: "Messages could not confirm the new time, so the message may still be "
        + "sent at the old one.")
  }

  /// Rewrites a scheduled message's text before it is sent. Nothing is delivered until its
  /// time, so this leaves no edit history; unlike `edit`, which amends a sent message.
  /// `formatting` is the whole formatting of the new text, as it is there.
  package func editScheduledMessage(
    chatGUID: String, messageGUID: String, partIndex: Int = 0, newText: String,
    formatting: [FormattedRange] = []
  ) async throws {
    try await subscription.require(.sendLater)
    let formattingReported = formatting.isEmpty ? nil : await door.reported(.textFormatting)
    let row = try await requirePending(messageGUID) {
      guard !newText.isEmpty else {
        throw InterfaceError.invalidRequest("`message` must not be empty")
      }
      try MessageSender.checkFormatting(
        formatting, text: newText, majorVersion: osMajorVersion, reported: formattingReported)
    }
    try await withMessages(for: "Send Later") { api in
      try await api.editScheduledMessage(
        MessageGUID(messageGUID), in: ChatIdentifier(chatGUID), partIndex: partIndex,
        newText: newText, formatting: formatting)
    }
    try await confirm(
      .text, of: row,
      otherwise: "Messages could not confirm the new text, so the message may still be "
        + "sent with the old text.")
  }

  /// Releases a scheduled message now. The row stops being pending and is delivered.
  ///
  /// A message released and not yet heard about is answered as sent, as an ordinary send is: a
  /// client told it failed would send it again.
  package func sendScheduledMessageNow(chatGUID: String, messageGUID: String) async throws {
    try await subscription.require(.sendLater)
    try await requirePending(messageGUID)
    try await withMessages(for: "Send Later") { api in
      try await api.sendScheduledMessageNow(
        MessageGUID(messageGUID), in: ChatIdentifier(chatGUID))
    }

    var released = false
    let outcome = try await poll(confirmation) { _ -> ScheduledMessageChange.Outcome? in
      guard let row = try await reader.messageReads.message(guid: messageGUID) else { return nil }
      released = !ScheduledMessageChange.isScheduled(row)
      return ScheduledMessageChange.release(of: row)
    }
    if outcome == .refused {
      throw InterfaceError.declined(
        "Messages could not send the message, and it is no longer scheduled. "
          + Self.refusalCauses,
        reason: "not_sent")
    }
    guard released else {
      throw InterfaceError.declined(
        "Messages did not send the message, so it is still scheduled.", reason: "still_scheduled")
    }
  }

  /// Appended to a refusal: the two causes a person can check.
  private static let refusalCauses =
    "This can happen when the recipient is not registered for iMessage or this Mac is offline."

  /// The checks every change makes, and the row as it stands before it.
  ///
  /// A message Send Later is not holding is refused: Messages performs these by sending the
  /// message again, so a second send-now would act on one already sent.
  ///
  /// - Parameter validate: the change's own check of its input, made before the row is read.
  @discardableResult
  private func requirePending(
    _ messageGUID: String, validate: () throws -> Void = {}
  ) async throws -> IMessageRow {
    try requireHelper(for: "Send Later")
    try await requireSendLaterSupported()
    try validate()
    let row = try await reader.requireMessage(messageGUID)
    guard ScheduledMessageChange.isPending(row) else {
      throw InterfaceError.invalidRequest("Send Later is not waiting to send that message")
    }
    return row
  }

  /// Waits for Apple's answer to an edit or a reschedule. No answer is refused like a "no":
  /// nothing has been sent, so asking again is safe.
  private func confirm(
    _ update: ScheduledMessageChange.Update, of before: IMessageRow, otherwise sentence: String
  ) async throws {
    let outcome = try await poll(confirmation) { _ -> ScheduledMessageChange.Outcome? in
      try await reader.messageReads.message(guid: before.guid).flatMap {
        ScheduledMessageChange.outcome(of: update, in: $0, since: before)
      }
    }
    guard outcome == .accepted else {
      throw InterfaceError.declined("\(sentence) \(Self.refusalCauses)", reason: "not_updated")
    }
  }
}
