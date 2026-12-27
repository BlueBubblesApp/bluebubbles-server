//  MCPDataSource
//  What the read tools ask of the server, in values that hold only what a tool may return.
//
//  The tools do not read rows. They ask this protocol, and its values have nowhere to put
//  what a tool must never return: `MCPAttachment` has an id, a type, a name and a size and no
//  path, `MCPAttachmentImage` has the converted picture and no path, and `MCPContact` has a
//  name and addresses and no note, birthday or picture. A field left off the type cannot be
//  leaked by a projection written later.
//
//  `InterfaceDataSource` is the one implementation the server runs, over the interfaces.
//  The seam is here so a tool's own rules (ceilings, cursors, the budget, the sanitizer) are
//  tested against a scripted source, and the adapter against a real schema.

import BBCore
import BBIMessageModel
import Foundation

/// A person in a conversation: the address Messages knows them by, and the name the address
/// book gives it when there is one.
package struct MCPParticipant: Sendable, Equatable {
  package let address: String
  package let name: String?

  package init(address: String, name: String? = nil) {
    self.address = address
    self.name = name
  }
}

package struct MCPChat: Sendable, Equatable {
  /// The chat's identifier as the database spells it. Opaque to a tool: it is handed back to
  /// the interfaces, which resolve it, and is never compared here.
  package let id: String
  package let displayName: String?
  package let participants: [MCPParticipant]
  package let isGroup: Bool
  package let service: String?
  package let lastMessageAt: Date?
  package let lastMessageText: String?

  package init(
    id: String, displayName: String? = nil, participants: [MCPParticipant] = [],
    isGroup: Bool = false, service: String? = nil, lastMessageAt: Date? = nil,
    lastMessageText: String? = nil
  ) {
    self.id = id
    self.displayName = displayName
    self.participants = participants
    self.isGroup = isGroup
    self.service = service
    self.lastMessageAt = lastMessageAt
    self.lastMessageText = lastMessageText
  }
}

/// What kind of thing an attachment is.
package enum MCPAttachmentKind: String, Sendable, CaseIterable {
  case image, video, audio, file

  /// The kind a MIME type names. Anything unrecognized, or none, is a `file`.
  package init(mimeType: String?) {
    let type = mimeType?.lowercased() ?? ""
    if type.hasPrefix("image/") {
      self = .image
    } else if type.hasPrefix("video/") {
      self = .video
    } else if type.hasPrefix("audio/") {
      self = .audio
    } else {
      self = .file
    }
  }

  /// The kind as a sentence names it.
  var phrase: String {
    switch self {
    case .image: "an image"
    case .video: "a video"
    case .audio: "a sound recording"
    case .file: "a file"
    }
  }
}

/// One attachment on a message: what a model needs to say what it is and to ask
/// `get_attachment` for it. Never where its file is.
package struct MCPAttachment: Sendable, Equatable {
  /// The attachment's GUID, which `get_attachment` takes.
  package let id: String
  package let kind: MCPAttachmentKind
  package let mimeType: String?
  /// The name its sender's device gave the file. Chosen by the sender, so it is quoted
  /// content, and never logged or audited.
  package let name: String?
  /// The size chat.db records, in bytes; nil when it records none.
  package let sizeBytes: Int64?

  package init(
    id: String, kind: MCPAttachmentKind, mimeType: String? = nil, name: String? = nil,
    sizeBytes: Int64? = nil
  ) {
    self.id = id
    self.kind = kind
    self.mimeType = mimeType
    self.name = name
    self.sizeBytes = sizeBytes
  }
}

/// An image attachment as `get_attachment` returns it: the attachment, and its picture
/// converted and bounded. No path: the bytes were read where the interfaces found them.
package struct MCPAttachmentImage: Sendable, Equatable {
  package let attachment: MCPAttachment
  /// JPEG or PNG.
  package let data: Data
  package let mimeType: String
  package let width: Int
  package let height: Int

  package init(
    attachment: MCPAttachment, data: Data, mimeType: String, width: Int, height: Int
  ) {
    self.attachment = attachment
    self.data = data
    self.mimeType = mimeType
    self.width = width
    self.height = height
  }
}

package struct MCPMessage: Sendable, Equatable {
  package let id: String
  /// The chat the message is in, when the read knows it.
  package let chatID: String?
  package let isFromMe: Bool
  /// Whether it is in the owner's chat with themself. Messages stores what they write there
  /// twice, and marks one copy as received from their own address.
  package let isInOwnChat: Bool
  /// Whether the owner wrote it, which decides whether its words may be taken as theirs.
  package var isByOwner: Bool { isFromMe || isInOwnChat }
  /// Who sent it. Nil when the person whose Mac this is sent it, or the sender is unknown.
  package let sender: MCPParticipant?
  package let sentAt: Date?
  package let text: String?
  package let attachments: [MCPAttachment]
  /// The message this one reacts to, when it is a reaction.
  package let reactionTo: String?
  /// The message whose thread this one was sent as a reply in, when it is a reply. What keeps
  /// a busy group's answers attached to their questions once the messages are read as a list.
  package let replyTo: String?
  package let isEdited: Bool
  package let isUnsent: Bool
  package let isPoll: Bool
  /// Messages' error code for a message it could not deliver (`message.error`), nil when it
  /// reported none. Messages can write it after the send returned, so a read is where an
  /// assistant learns of a failure its `send_message` result did not show.
  package let errorCode: Int?
  /// How far a message this Mac sent got. Nil for a message somebody else sent.
  package let delivery: Delivery?
  package let deliveredAt: Date?
  /// When its recipient read it, never when the owner read theirs.
  package let readAt: Date?

  package enum Delivery: String, Sendable, CaseIterable {
    /// Held by Send Later. It has not gone out, though Messages marks it sent.
    case scheduled
    case sending, sent, delivered, read
    case notDelivered = "not_delivered"
  }

  package init(
    id: String, chatID: String? = nil, isFromMe: Bool = false, isInOwnChat: Bool = false,
    sender: MCPParticipant? = nil,
    sentAt: Date? = nil, text: String? = nil, attachments: [MCPAttachment] = [],
    reactionTo: String? = nil, replyTo: String? = nil, isEdited: Bool = false,
    isUnsent: Bool = false, isPoll: Bool = false, errorCode: Int? = nil,
    delivery: Delivery? = nil, deliveredAt: Date? = nil, readAt: Date? = nil
  ) {
    self.delivery = delivery
    self.deliveredAt = deliveredAt
    self.readAt = readAt
    self.id = id
    self.chatID = chatID
    self.isFromMe = isFromMe
    self.isInOwnChat = isInOwnChat
    self.sender = sender
    self.sentAt = sentAt
    self.text = text
    self.attachments = attachments
    self.reactionTo = reactionTo
    self.replyTo = replyTo
    self.isEdited = isEdited
    self.isUnsent = isUnsent
    self.isPoll = isPoll
    self.errorCode = errorCode
  }
}

/// A message read across every chat, with the chat it is in, so a model can place it without
/// asking for the chat.
package struct MCPRecentMessage: Sendable, Equatable {
  package let message: MCPMessage
  /// The chat, with its name and participants. No last message: the message is beside it.
  package let chat: MCPChat

  package init(message: MCPMessage, chat: MCPChat) {
    self.message = message
    self.chat = chat
  }
}

/// A reaction somebody added.
package struct MCPReactionEvent: Sendable, Equatable {
  /// Who reacted, when and in which chat. Its text is Messages' own wording of the reaction.
  package let event: MCPRecentMessage
  package let name: String
  package let emoji: String?
  /// The message it is on, or nil when that is gone.
  package let target: MCPMessage?

  package init(event: MCPRecentMessage, name: String, emoji: String?, target: MCPMessage?) {
    self.event = event
    self.name = name
    self.emoji = emoji
    self.target = target
  }
}

/// A vote somebody cast, with the poll as it now stands.
package struct MCPVoteEvent: Sendable, Equatable {
  package let event: MCPRecentMessage
  package let poll: MCPPoll
  /// The voter's whole selection.
  package let optionIDs: [String]

  package init(event: MCPRecentMessage, poll: MCPPoll, optionIDs: [String]) {
    self.event = event
    self.poll = poll
    self.optionIDs = optionIDs
  }
}

/// What `search_messages` looks for. Every condition given has to hold.
package struct MCPMessageSearch: Sendable, Equatable {
  package var text: String?
  package var chatID: String?
  /// Who sent it, by address. Empty for anybody.
  package var from: [String] = []
  /// True for only the owner's messages, false for only other people's.
  package var isFromMe: Bool?
  package var contains: MessageContentKind?
  package var since: Date?
}

package struct MCPUnansweredQuery: Sendable, Equatable {
  package var waitingOnOwner: Bool
  package var since: Date
  package var before: Date
  package var includeGroups: Bool
}

/// A person in the address book.
package struct MCPContact: Sendable, Equatable {
  /// `ContactInterface.displayName(for:)`, the name every other surface gives the contact.
  /// Nil for a record filed under a family name alone, which that rule names nothing.
  package let name: String?
  package let addresses: [String]

  package init(name: String?, addresses: [String]) {
    self.name = name
    self.addresses = addresses
  }
}

/// What `get_server_status` reports about the server. Nothing here says how to reach it.
package struct MCPServerStatus: Sendable, Equatable {
  package let serverVersion: String
  package let macOSVersion: String
  /// Whether the message search index is built. Without it a search reaches almost nothing
  /// sent on macOS 26 and later, where the text column is empty (`docs/SEARCH.md`).
  package let searchIndexReady: Bool
  /// Whether the Private API helper is connected.
  package let privateAPIConnected: Bool

  package init(
    serverVersion: String, macOSVersion: String, searchIndexReady: Bool,
    privateAPIConnected: Bool
  ) {
    self.serverVersion = serverVersion
    self.macOSVersion = macOSVersion
    self.searchIndexReady = searchIndexReady
    self.privateAPIConnected = privateAPIConnected
  }
}

/// Why a read could not be answered, in a sentence a model can act on.
package enum MCPDataError: BBError, Equatable {
  case unknownChat
  /// The access token may read only chosen chats, and this is not one of them.
  case chatNotReadable
  /// The message database cannot be read right now.
  case messagesUnavailable
  /// The Contacts integration is switched off.
  case contactsDisabled
  /// No message in any chat carries an attachment with that id.
  case unknownAttachment
  /// The attachment is not an image, so there is no picture to return.
  case attachmentNotAnImage(MCPAttachmentKind)
  /// The attachment's file is not on this Mac: offloaded to iCloud, or never downloaded.
  case attachmentNotOnThisMac
  /// The file is here and could not be read as an image.
  case attachmentUnreadable
  /// No encoding of the image fits the size a result may carry.
  case attachmentTooLarge

  package var code: String {
    switch self {
    case .unknownChat: "mcp.unknown_chat"
    case .chatNotReadable: "mcp.chat_not_readable"
    case .messagesUnavailable: "mcp.messages_unavailable"
    case .contactsDisabled: "mcp.contacts_disabled"
    case .unknownAttachment: "mcp.unknown_attachment"
    case .attachmentNotAnImage: "mcp.attachment_not_an_image"
    case .attachmentNotOnThisMac: "mcp.attachment_not_on_this_mac"
    case .attachmentUnreadable: "mcp.attachment_unreadable"
    case .attachmentTooLarge: "mcp.attachment_too_large"
    }
  }

  package var domain: Subsystem { .interfaces }
  package var title: String { "An assistant's request could not be answered" }

  package var body: String {
    switch self {
    case .unknownChat:
      "There is no chat with that chat_id. Use list_chats to find the chat's identifier."
    case .chatNotReadable:
      "This access token may read only the chats chosen for it, and that is not one of them. "
        + "The person who runs the server can change them with Edit, beside the token on "
        + "the Agent & MCP page in the server app."
    case .messagesUnavailable:
      "The server cannot read the Messages database right now. It may still be starting, or "
        + "it may be missing Full Disk Access. Ask the person who runs it to check the server."
    case .contactsDisabled:
      "The Contacts integration is switched off on this server, so contacts cannot be looked "
        + "up. It is turned on under All Integrations in the server app."
    case .unknownAttachment:
      "There is no attachment with that attachment_id in any chat. Use the attachment_id "
        + "of an attachment on a message a read returned."
    case .attachmentNotAnImage(let kind):
      "That attachment is \(kind.phrase), not an image, and only images can be "
        + "viewed. save_attachment gives you the file itself."
    case .attachmentNotOnThisMac:
      "That image is not stored on this Mac: Messages has offloaded it to iCloud, or never "
        + "downloaded it, and this server does not download it. It can be viewed once Messages "
        + "on the Mac has it again."
    case .attachmentUnreadable:
      "That attachment's file could not be read as an image."
    case .attachmentTooLarge:
      "That image could not be made small enough to return, even scaled down."
    }
  }
}

/// What an assistant can be shown, for one access token at a time.
///
/// `limited(to:)` is the one place a token's chat list confines reading. The endpoint takes
/// it before any tool or event runs, so a tool written later is confined without saying so.
package protocol MCPDataSource: Sendable {
  /// This source, showing only what `chats` allows. Contacts are not a chat and are left to
  /// their own grant.
  func limited(to chats: MCPChatAllowlist) -> any MCPDataSource

  /// The rows of the chats that may be read, or nil for every chat.
  func readableChatRows() async throws -> Set<Int64>?

  /// The chats the server's owner has with themself, of those that may be read, most
  /// recently active first.
  func ownChatIDs() async throws -> [String]

  /// The row of the chat `chatID` names.
  ///
  /// - Throws: `MCPDataError.unknownChat` or `.chatNotReadable`.
  func chatRow(_ chatID: String) async throws -> Int64

  /// What the event log needs to judge a message that was just announced, or nil for one
  /// that is no event: a change to a group, a reaction taken back, a message still waiting to
  /// be sent, one with nothing in it, or one in no chat.
  func arrival(_ messageID: String) async throws -> MCPArrival?

  /// These messages with their chats, in no particular order, less any that are gone or may
  /// not be read.
  func messages(withIDs ids: [String]) async throws -> [MCPRecentMessage]

  /// These reactions, on the same terms. One taken back is gone.
  func reactions(withIDs ids: [String]) async throws -> [MCPReactionEvent]

  /// These poll votes, on the same terms. One its voter has replaced is gone.
  func votes(withIDs ids: [String]) async throws -> [MCPVoteEvent]

  /// The poll the message `messageID` is part of, in the chat `chatID` names.
  func poll(_ messageID: String, inChat chatID: String) async throws -> MCPPoll

  /// The server's messages waiting to be sent later, soonest first.
  func scheduledMessages() async throws -> MCPScheduledMessages

  func status() async -> MCPServerStatus

  /// Chats, most recently active first, archived ones left out.
  func chats(limit: Int, offset: Int) async throws -> [MCPChat]

  /// One chat's messages, newest first, at or before `before` when it is given.
  ///
  /// - Throws: `MCPDataError.unknownChat` when no chat has that identifier.
  func messages(
    inChat chatID: String, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPMessage]

  /// When a message in the chat `chatID` names was sent, or nil when it is not in that chat.
  func sentAt(_ messageID: String, inChat chatID: String) async throws -> Date?

  /// One chat's messages at or after `after`, OLDEST first.
  func messages(inChat chatID: String, after: Date, limit: Int) async throws -> [MCPMessage]

  /// Messages matching every condition of `search`, newest first, reactions left out.
  ///
  /// - Throws: `MCPDataError.unknownChat` when it names a chat there is none of.
  func search(
    _ search: MCPMessageSearch, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPMessage]

  /// The last message of each conversation nobody has answered, newest first.
  func unanswered(_ query: MCPUnansweredQuery, limit: Int, offset: Int) async throws
    -> [MCPRecentMessage]

  /// Messages in every chat sent at or after `since` (and at or before `before`, when it is
  /// given), newest first, reactions left out. With `unreadOnly`, only messages somebody
  /// else sent that have not been read. One query across every chat, never one per chat.
  func recentMessages(
    since: Date, unreadOnly: Bool, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPRecentMessage]

  /// - Throws: `MCPDataError.contactsDisabled` while the integration is off.
  func contacts(matching query: String, limit: Int) async throws -> [MCPContact]

  /// The image attachment `id` names, converted to JPEG or PNG and no larger than `bounds`,
  /// when a message in a chat carries it and its file is already on this Mac. Never fetches
  /// a file from iCloud.
  ///
  /// - Throws: `MCPDataError.unknownAttachment`, `.attachmentNotAnImage`,
  ///   `.attachmentNotOnThisMac`, `.attachmentUnreadable` or `.attachmentTooLarge`.
  func attachmentImage(id: String, bounds: MCPImageBounds) async throws -> MCPAttachmentImage

  /// Puts a copy of an attachment's file, as it was sent, in the folder files are sent from,
  /// for the token `client`.
  ///
  /// - Throws: `MCPDataError.unknownAttachment`, or a sentence saying why there is no file.
  func saveAttachment(id: String, for client: String) async throws -> MCPSavedAttachment
}

/// An attachment `save_attachment` put where the assistant can use it.
package struct MCPSavedAttachment: Sendable, Equatable {
  package let attachment: MCPAttachment
  package let fileName: String
  /// Where it is, with `~` for the home folder. The one path an assistant is told: it is in
  /// the server's own folder, never where Messages keeps the original.
  package let path: String
  package let byteCount: Int
  package let deletedAfter: Date

  package init(
    attachment: MCPAttachment, fileName: String, path: String, byteCount: Int, deletedAfter: Date
  ) {
    self.attachment = attachment
    self.fileName = fileName
    self.path = path
    self.byteCount = byteCount
    self.deletedAfter = deletedAfter
  }
}

/// How large a picture `get_attachment` returns may be.
package struct MCPImageBounds: Sendable, Equatable {
  /// The longest edge, in pixels.
  package let maximumEdge: Int
  /// The encoded image, in bytes, before base64.
  package let byteLimit: Int

  package init(maximumEdge: Int, byteLimit: Int) {
    self.maximumEdge = maximumEdge
    self.byteLimit = byteLimit
  }
}
