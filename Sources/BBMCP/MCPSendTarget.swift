//  MCPSendTarget
//  What the sending tools ask of the server: which chat a `chat_id` names, and the send, or
//  the scheduled message that sends later.
//
//  The tools never reach Messages. They ask this protocol, whose one implementation the
//  server runs is `InterfaceDataSource`, over the same send interface the REST routes use.
//  The seam is here so the sending rules (`MCPSendGate`) are tested against a target that
//  records what it was asked to send and sends nothing.
//
//  **Two things here take an address**, `startChat(_:)` and a change that adds a person, and
//  both are for tools behind the chats grant alone. Everything else names a chat by the
//  identifier a read returned, and `chat(_:)` refuses one that names no row, so the send grant
//  reaches nobody who is not already in a conversation.

import BBCore
import BBInterfaces
import Foundation

/// Which of the two schedulers holds a message until it is due.
package enum MCPScheduler: String, Sendable, CaseIterable {
  /// Apple's Send Later: sent whether or not this Mac is awake, and seen in Messages.
  case sendLater = "send_later"
  /// This server's own timer.
  case server = "bluebubbles"

  /// For a tool's result, in a model's terms.
  static let schema: JSONValue = .object([
    "type": .array([.string("string"), .string("null")]),
    "enum": .array(allCases.map { .string($0.rawValue) } + [.null]),
    "description": .string(
      "What is holding the message. send_later is Apple's Send Later: it is sent even if this "
        + "Mac is asleep, and the person sees it waiting in the chat in Messages. bluebubbles "
        + "is this server: the Mac has to be awake with BlueBubbles running at that time, and "
        + "the person sees it under Scheduled Messages in the server app."),
  ])
}

/// A chat a `chat_id` resolved to.
package struct MCPChatReference: Sendable, Equatable {
  /// The chat's row. Two identifiers name one chat when they resolve to one row, which is
  /// how an allowlist entry is matched: the identifiers themselves are never compared.
  package let row: Int64
  /// What a person would call the chat: its name, or the people in it. Shown in the
  /// notification a send raises, and never logged or recorded.
  package let name: String
  package let isGroup: Bool
  /// The addresses of the other people in it.
  package let participants: [String]

  package init(row: Int64, name: String, isGroup: Bool = false, participants: [String] = []) {
    self.row = row
    self.name = name
    self.isGroup = isGroup
    self.participants = participants
  }
}

/// What a send produced.
package struct MCPSentMessage: Sendable, Equatable {
  /// The new message's identifier, when Messages reported one. For a scheduled message, the
  /// scheduled message's own id, which is what the Scheduled Messages page knows it by.
  package let id: String?
  /// Whether Messages itself named `id` and the message is there under it. False when the
  /// message was found by looking for its words, which can find one the person wrote.
  package let isNamedByMessages: Bool
  package let sentAt: Date?
  /// When a scheduled message is due. Nil for a send made now.
  package let scheduledFor: Date?
  /// What holds a scheduled message. Nil for a send made now.
  package let scheduler: MCPScheduler?
  /// How a scheduled message repeats. Nil for one that is sent once.
  package let repeats: ScheduleInterface.Repeats?
  /// Messages' error code when the row it wrote for the send says it was not delivered, nil
  /// when it said nothing by the time the row was read.
  package let errorCode: Int?
  /// The chat a new conversation was given. Nil for a send to a chat that existed.
  package let chatID: String?
  /// The FaceTime link that was made, and nil for anything else.
  package let link: String?

  package init(
    id: String?, sentAt: Date?, scheduledFor: Date? = nil, scheduler: MCPScheduler? = nil,
    repeats: ScheduleInterface.Repeats? = nil, errorCode: Int? = nil, chatID: String? = nil,
    link: String? = nil, isNamedByMessages: Bool = false
  ) {
    self.isNamedByMessages = isNamedByMessages
    self.repeats = repeats
    self.scheduler = scheduler
    self.chatID = chatID
    self.link = link
    self.id = id
    self.sentAt = sentAt
    self.scheduledFor = scheduledFor
    self.errorCode = errorCode
  }

  /// `id`, when it is certain to be this message's.
  var identifierFromMessages: String? { isNamedByMessages ? id : nil }
}

/// A conversation to start, with its first message.
package struct MCPNewChat: Sendable, Equatable {
  package let addresses: [String]
  /// `iMessage` or `SMS`, when the call named one. Nil leaves it to the server, which knows a
  /// chat's service or asks Apple once: `HandleInterface.service(reaching:)`.
  package let service: String?
  package let text: String

  package init(addresses: [String], service: String?, text: String) {
    self.addresses = addresses
    self.service = service
    self.text = text
  }
}

/// A change to a chat that puts no message in it.
package enum MCPChatChange: Sendable, Equatable {
  case read(Bool)
  case pinned(Bool)
  /// Muted until a time, or until it is unmuted when that is nil.
  case muted(until: Date?)
  case unmuted
  case renamed(String)
  case added(String)
  case removed(String)
}

/// The tapbacks with a name.
package enum MCPReaction: String, Sendable, CaseIterable {
  case love, like, dislike, laugh, emphasize, question

  /// The tapback as an emoji, for a reader who is told of one.
  package var symbol: String {
    switch self {
    case .love: "\u{2764}\u{FE0F}"
    case .like: "\u{1F44D}"
    case .dislike: "\u{1F44E}"
    case .laugh: "\u{1F602}"
    case .emphasize: "\u{203C}\u{FE0F}"
    case .question: "\u{2753}"
    }
  }
}

/// A reaction to add or take back: a named one, or one emoji.
package struct MCPReactionRequest: Sendable, Equatable {
  package enum Kind: Sendable, Equatable {
    case named(MCPReaction)
    case emoji(String)
  }
  package let kind: Kind
  package let isRemoval: Bool

  package init(_ kind: Kind, isRemoval: Bool = false) {
    self.kind = kind
    self.isRemoval = isRemoval
  }

  /// The send interface's spelling: a removal is the name behind a minus sign.
  package var name: String {
    let base = if case .named(let reaction) = kind { reaction.rawValue } else { "emoji" }
    return isRemoval ? "-" + base : base
  }

  package var emoji: String? {
    if case .emoji(let emoji) = kind { emoji } else { nil }
  }
}

/// A message a tool names, as far as whether it may be replied to, reacted to or changed.
package struct MCPTargetMessage: Sendable, Equatable {
  package let isFromMe: Bool
  package let isUnsent: Bool
  package let sentAt: Date?

  package init(isFromMe: Bool, isUnsent: Bool = false, sentAt: Date? = nil) {
    self.isFromMe = isFromMe
    self.isUnsent = isUnsent
    self.sentAt = sentAt
  }
}

package protocol MCPSendTarget: Sendable {
  /// The chat `chatID` names.
  ///
  /// - Throws: `MCPDataError.unknownChat` when it names no chat.
  func chat(_ chatID: String) async throws -> MCPChatReference

  /// The message `messageID` names, or nil when there is none by that id in `chat`.
  func message(_ messageID: String, in chat: MCPChatReference) async throws -> MCPTargetMessage?

  /// Whether the Private API helper is connected, which everything but plain text and a file
  /// needs.
  func privateAPIConnected() async -> Bool

  /// Whether polls can be sent, which needs macOS 26 besides the helper.
  func pollsAvailable() async -> Bool

  func sendText(_ message: MCPOutgoingText, toChat chatID: String) async throws -> MCPSentMessage

  /// The folder a file has to be in to be sent, as an assistant is told of it.
  func outgoingFolder() async -> String?

  /// What the file `name` in that folder is.
  ///
  /// - Throws: `OutgoingFiles.Refusal` when it may not be sent.
  func outgoingFile(named name: String) async throws -> OutgoingFiles.File

  /// Sends the file `name` in that folder to an existing chat, with no text beside it.
  func sendFile(named name: String, toChat chatID: String) async throws -> MCPSentMessage

  func react(
    _ reaction: MCPReactionRequest, toMessage messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage

  /// Replaces a message's text and all its formatting, and answers once Messages has
  /// recorded it.
  func edit(
    _ messageID: String, to text: String, formatting: [PhraseFormatting]
  ) async throws -> MCPSentMessage

  func unsend(_ messageID: String) async throws -> MCPSentMessage

  func createPoll(
    title: String, options: [String], inChat chatID: String
  ) async throws -> MCPSentMessage

  /// Casts the owner's whole vote. An empty list takes it back.
  func vote(
    for optionIDs: [String], inPoll messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage

  func addOption(
    _ text: String, toPoll messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage

  /// Whether the scheduled message `id` is waiting to be sent to `chat`.
  func isScheduled(_ id: String, in chat: MCPChatReference) async throws -> Bool

  func cancelScheduled(_ id: String, inChat chatID: String) async throws -> MCPSentMessage

  /// Starts a conversation by sending its first message. With people who already share a chat
  /// it goes to that one.
  func startChat(_ chat: MCPNewChat) async throws -> MCPSentMessage

  /// Changes a chat, and answers once Messages shows the change, for a change it shows.
  func change(_ change: MCPChatChange, inChat chatID: String) async throws

  /// Whether a FaceTime link can be made now, which needs FaceTime's own helper.
  func faceTimeLinksAvailable() async -> Bool

  /// Makes a FaceTime link, inviting nobody.
  func makeFaceTimeLink() async throws -> String

  /// Queues plain text for an existing chat, to be sent at `date`: by Apple's Send Later when
  /// it will take the message, and otherwise by the server's scheduler. The result says which.
  ///
  /// A repeating message is always the server's: Send Later sends once.
  ///
  /// One the server holds is an ordinary scheduled message, which the Scheduled Messages page
  /// lists and can delete. It is marked as the token `clientID`'s, so the scheduler can ask
  /// again, when it is due, whether that token may still send. Apple asks nobody.
  func schedule(
    _ text: String, toChat chatID: String, at date: Date,
    repeating repeats: ScheduleInterface.Repeats?, forClient clientID: String
  ) async throws -> MCPSentMessage
}

extension MCPSendTarget {
  package func isMessage(_ messageID: String, in chat: MCPChatReference) async throws -> Bool {
    try await message(messageID, in: chat) != nil
  }
}

/// A target that refuses everything, for the parts of `MCPSendTarget` a target does not have.
///
/// The defaults are here, and not on the protocol itself, so the server's own target cannot
/// leave one out and quietly refuse.
package protocol MCPRefusingTarget: MCPSendTarget {}

extension MCPRefusingTarget {
  package func chat(_ chatID: String) async throws -> MCPChatReference {
    throw MCPDataError.unknownChat
  }
  package func message(
    _ messageID: String, in chat: MCPChatReference
  ) async throws -> MCPTargetMessage? { nil }
  package func privateAPIConnected() async -> Bool { false }
  package func pollsAvailable() async -> Bool { false }
  package func outgoingFolder() async -> String? { nil }
  package func outgoingFile(named name: String) async throws -> OutgoingFiles.File {
    throw OutgoingFiles.Refusal.missing
  }
  package func isScheduled(_ id: String, in chat: MCPChatReference) async throws -> Bool { false }

  package func sendText(
    _ message: MCPOutgoingText, toChat chatID: String
  ) async throws -> MCPSentMessage { throw MCPDataError.messagesUnavailable }
  package func sendFile(
    named name: String, toChat chatID: String
  ) async throws -> MCPSentMessage { throw MCPDataError.messagesUnavailable }
  package func react(
    _ reaction: MCPReactionRequest, toMessage messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage { throw MCPDataError.messagesUnavailable }
  package func edit(
    _ messageID: String, to text: String, formatting: [PhraseFormatting]
  ) async throws -> MCPSentMessage { throw MCPDataError.messagesUnavailable }
  package func unsend(_ messageID: String) async throws -> MCPSentMessage {
    throw MCPDataError.messagesUnavailable
  }
  package func createPoll(
    title: String, options: [String], inChat chatID: String
  ) async throws -> MCPSentMessage { throw MCPDataError.messagesUnavailable }
  package func vote(
    for optionIDs: [String], inPoll messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage { throw MCPDataError.messagesUnavailable }
  package func addOption(
    _ text: String, toPoll messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage { throw MCPDataError.messagesUnavailable }
  package func cancelScheduled(
    _ id: String, inChat chatID: String
  ) async throws -> MCPSentMessage {
    throw MCPDataError.messagesUnavailable
  }
  package func startChat(_ chat: MCPNewChat) async throws -> MCPSentMessage {
    throw MCPDataError.messagesUnavailable
  }
  package func change(_ change: MCPChatChange, inChat chatID: String) async throws {
    throw MCPDataError.messagesUnavailable
  }
  package func faceTimeLinksAvailable() async -> Bool { false }
  package func makeFaceTimeLink() async throws -> String {
    throw MCPDataError.messagesUnavailable
  }
  package func schedule(
    _ text: String, toChat chatID: String, at date: Date,
    repeating repeats: ScheduleInterface.Repeats?, forClient clientID: String
  ) async throws -> MCPSentMessage { throw MCPDataError.messagesUnavailable }
}

/// The target of an endpoint that was given none: every chat is unknown and nothing is sent.
struct NoSendTarget: MCPRefusingTarget {}
