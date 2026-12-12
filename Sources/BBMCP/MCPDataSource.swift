//  MCPDataSource
//  What the read tools ask of the server, in values that hold only what a tool may return.
//
//  The tools do not read rows. They ask this protocol, and its values have nowhere to put
//  what a tool must never return: `MCPMessage` has no file name, no path and no bytes for an
//  attachment (only a kind), and `MCPContact` has a name and addresses and no note, birthday
//  or picture. A field left off the type cannot be leaked by a projection written later.
//
//  `InterfaceDataSource` is the one implementation the server runs, over the interfaces.
//  The seam is here so a tool's own rules (ceilings, cursors, the budget, the sanitizer) are
//  tested against a scripted source, and the adapter against a real schema.

import BBCore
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

/// What kind of thing an attachment is. All a tool says about one.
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
}

package struct MCPMessage: Sendable, Equatable {
  package let id: String
  /// The chat the message is in, when the read knows it.
  package let chatID: String?
  package let isFromMe: Bool
  /// Who sent it. Nil when the person whose Mac this is sent it, or the sender is unknown.
  package let sender: MCPParticipant?
  package let sentAt: Date?
  package let text: String?
  package let attachments: [MCPAttachmentKind]
  /// The message this one reacts to, when it is a reaction.
  package let reactionTo: String?
  package let isEdited: Bool
  package let isUnsent: Bool

  package init(
    id: String, chatID: String? = nil, isFromMe: Bool = false, sender: MCPParticipant? = nil,
    sentAt: Date? = nil, text: String? = nil, attachments: [MCPAttachmentKind] = [],
    reactionTo: String? = nil, isEdited: Bool = false, isUnsent: Bool = false
  ) {
    self.id = id
    self.chatID = chatID
    self.isFromMe = isFromMe
    self.sender = sender
    self.sentAt = sentAt
    self.text = text
    self.attachments = attachments
    self.reactionTo = reactionTo
    self.isEdited = isEdited
    self.isUnsent = isUnsent
  }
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
  /// Whether the Private API helper is connected, which reactions need.
  package let reactionsAvailable: Bool

  package init(
    serverVersion: String, macOSVersion: String, searchIndexReady: Bool,
    reactionsAvailable: Bool
  ) {
    self.serverVersion = serverVersion
    self.macOSVersion = macOSVersion
    self.searchIndexReady = searchIndexReady
    self.reactionsAvailable = reactionsAvailable
  }
}

/// Why a read could not be answered, in a sentence a model can act on.
package enum MCPDataError: BBError, Equatable {
  case unknownChat
  /// The message database cannot be read right now.
  case messagesUnavailable
  /// The Contacts integration is switched off.
  case contactsDisabled

  package var code: String {
    switch self {
    case .unknownChat: "mcp.unknown_chat"
    case .messagesUnavailable: "mcp.messages_unavailable"
    case .contactsDisabled: "mcp.contacts_disabled"
    }
  }

  package var domain: Subsystem { .interfaces }
  package var title: String { "An assistant's request could not be answered" }

  package var body: String {
    switch self {
    case .unknownChat:
      "There is no chat with that chat_id. Use list_chats to find the chat's identifier."
    case .messagesUnavailable:
      "The server cannot read the Messages database right now. It may still be starting, or "
        + "it may be missing Full Disk Access. Ask the person who runs it to check the server."
    case .contactsDisabled:
      "The Contacts integration is switched off on this server, so contacts cannot be looked "
        + "up. It is turned on under Integrations in the server app."
    }
  }
}

package protocol MCPDataSource: Sendable {
  func status() async -> MCPServerStatus

  /// Chats, most recently active first, archived ones left out.
  func chats(limit: Int, offset: Int) async throws -> [MCPChat]

  /// One chat's messages, newest first, at or before `before` when it is given.
  ///
  /// - Throws: `MCPDataError.unknownChat` when no chat has that identifier.
  func messages(
    inChat chatID: String, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPMessage]

  /// Messages whose text contains `text`, newest first, reactions left out.
  ///
  /// - Throws: `MCPDataError.unknownChat` when `chatID` is given and names no chat.
  func search(
    text: String, inChat chatID: String?, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPMessage]

  /// - Throws: `MCPDataError.contactsDisabled` while the integration is off.
  func contacts(matching query: String, limit: Int) async throws -> [MCPContact]
}
