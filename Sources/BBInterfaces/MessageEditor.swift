//  MessageEditor
//  Changing a message that already exists: editing, unsending, notifying anyway, and the
//  media Messages rendered for one.
//
//  Each of these throws rather than degrading, so a client can tell "this needs a feature you
//  do not have" from "this went wrong". Each waits for the row to change, through
//  `SentMessages`, rather than for it to exist: it already does.

import BBCore
import BBEvents
import BBIMessage
import BBPrivateAPIContract
import BBSerialization
import Foundation
import Logging

package struct MessageEditor: MessagesBackedInterface {

  /// The roles this interface calls, and no more.
  package typealias Helper = any PrivateAPIConnection & MessageMutation & MessageQuerying

  /// The helper, reachable only inside `withMessages`; see `MessagesDoor`.
  let door: MessagesDoor<Helper>
  private let reader: MessageReader
  private let sentMessages: SentMessages
  /// The macOS this server is running on, for the formatting gate; see `MessageSender`.
  private let osMajorVersion: Int
  private let logger: Logger

  package init(
    reader: MessageReader,
    privateAPI: Helper?,
    osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
    events: EventBus? = nil,
    logger: Logger = Logger(label: "bluebubbles.interface.message")
  ) {
    self.door = MessagesDoor(privateAPI, logger: logger)
    self.reader = reader
    self.sentMessages = SentMessages(reader: reader, events: events, logger: logger)
    self.osMajorVersion = osMajorVersion
    self.logger = logger
  }

  /// Edits a message and answers with the edited row.
  ///
  /// The wait is different in kind from a send's. Nothing new appears: an existing row is
  /// MUTATED, so waiting for it to exist would return immediately with the message as it
  /// was before the edit, which is the pre-edit text a client would then display as though
  /// the edit had failed. What it waits for is `dateEdited` moving past what it was.
  ///
  /// - Parameter formatting: the whole formatting of the new text. An edit replaces the
  ///   part's text and its styles together, so none here leaves the message plain, whatever
  ///   it was before. Held to the same gate and range rules as a send's.
  package func edit(
    guid: String,
    partIndex: Int,
    newText: String,
    formatting: [FormattedRange] = [],
    backwardCompatibilityText: String
  ) async throws -> MessageSender.SendOutcome {
    try requireHelper(for: "editing a message")
    try MessageSender.checkFormatting(
      formatting, text: newText, majorVersion: osMajorVersion,
      reported: formatting.isEmpty ? nil : await door.reported(.textFormatting))
    // Message first, then its chat: the two refusals are different sentences in the
    // reference and this is the order that makes them mean what they say.
    //
    // Read BEFORE the edit. A message edited twice already has a `dateEdited`, so
    // "is it set" is not the question; "is it later than it was" is.
    let previousEdit = try await reader.requireMessage(guid).dateEdited
    let chat = try await reader.owningChat(of: guid)
    logger.messageMutation(
      "Editing a message", guid: guid, chat: chat.rawValue,
      extra: [
        "partIndex": .stringConvertible(partIndex), "chars": .stringConvertible(newText.count),
      ])

    try await withMessages(for: "editing a message") { api in
      try await api.editMessage(
        MessageGUID(guid), in: chat, partIndex: partIndex,
        newText: newText, formatting: formatting,
        backwardCompatibilityText: backwardCompatibilityText
      )
    }
    return try await sentMessages.mutated(guid: guid, past: previousEdit)
  }

  /// Unsends a message and answers with the retracted row.
  ///
  /// Watches `dateEdited`, not `dateRetracted`, which looks like a mistake and is not: an
  /// unsend is recorded as an edit that empties the part, so `date_edited` is the column
  /// Messages moves. The reference watches the same one, and watching `dateRetracted`
  /// instead would wait out the full timeout on every successful unsend.
  package func unsend(guid: String, partIndex: Int) async throws -> MessageSender.SendOutcome {
    try requireHelper(for: "unsending a message")
    let previousEdit = try await reader.requireMessage(guid).dateEdited
    let chat = try await reader.owningChat(of: guid)
    logger.messageMutation(
      "Unsending a message", guid: guid, chat: chat.rawValue,
      extra: ["partIndex": .stringConvertible(partIndex)])

    try await withMessages(for: "unsending a message") { api in
      try await api.unsendMessage(MessageGUID(guid), in: chat, partIndex: partIndex)
    }
    return try await sentMessages.mutated(guid: guid, past: previousEdit)
  }

  /// Rings a silenced message through, and answers with the notified row.
  ///
  /// Refused when the recipient has already been notified: the reference checks
  /// `didNotifyRecipient` before calling Messages, because the flag is what the wait below
  /// keys on: asking twice would leave it already true and answer instantly with a
  /// notification that never went out.
  package func notify(guid: String) async throws -> MessageSender.SendOutcome {
    try requireHelper(for: "notify anyway")
    let row = try await reader.requireMessage(guid)
    guard row.didNotifyRecipient != true else {
      throw InterfaceError.invalidRequest(
        "The recipient has already been notified of this message!")
    }

    let chat = try await reader.owningChat(of: guid)
    logger.messageMutation("Notifying anyway", guid: guid, chat: chat.rawValue)
    try await withMessages(for: "notify anyway") { api in
      try await api.notifyAnyways(MessageGUID(guid), in: chat)
    }

    let notified = try await sentMessages.poll(policy: .mutation) {
      let projection = try await self.reader.find(guid: guid, query: SentMessages.sendQuery)
      return projection?.row.didNotifyRecipient == true ? projection : nil
    }
    return MessageSender.SendOutcome(backend: .privateAPI, messageGUID: guid, message: notified)
  }

  /// The rendered media of a Digital Touch or handwritten message.
  ///
  /// In the reference's order and with its refusals: the message, then its chat, each a 400,
  /// and then a 404 `No embedded media found!` when the plugin produced nothing. A 500
  /// `iMessage Error` there would tell a client to retry what will never succeed.
  package func embeddedMediaPath(guid: String) async throws -> String {
    try requireHelper(for: "embedded media")
    try await reader.requireMessage(guid)
    _ = try await reader.owningChat(of: guid)
    let path = try await withMessages(for: "embedded media") { api in
      try await api.balloonBundleMediaPath(for: MessageGUID(guid))
    }
    guard let path else {
      throw InterfaceError.notFound(ReferenceMessages.embeddedMediaNotFound)
    }
    return path
  }
}

extension Logger {
  /// One debug line per change to a message (an edit, an unsend, a notify-anyway, a reaction,
  /// a sticker), on entry, from `MessageEditor` and `MessageSender` alike. A message GUID is
  /// opaque; the chat is redacted because a direct chat's GUID is the other party's address.
  /// Never the text.
  func messageMutation(
    _ what: String, guid: String, chat: String, extra: Logger.Metadata = [:]
  ) {
    var metadata: Logger.Metadata = [
      "guid": .string(guid),
      "chat": .string(Redaction.chatGUID(chat)),
    ]
    metadata.merge(extra) { _, new in new }
    debug("\(what)", metadata: metadata)
  }
}
