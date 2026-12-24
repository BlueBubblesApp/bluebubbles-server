//  MCPTokenDraft
//  What the New Token sheet holds, and what creating the token asks the server for.
//
//  Off the view so the rules can be asserted: a token always reads, a chat allowlist that is
//  switched on with nothing ticked is an allowlist of nothing (which is what the server
//  stores and enforces, and is not the same as no allowlist), and the lifetime offered first
//  is the server's own default.
//
//  See `docs/MCP.md`.

import BBAuth
import BBCore
import Foundation

/// How long a new token lasts, as the sheet offers it.
///
/// The case is identity; `title` is what a person reads, and `lifetime` is what the server
/// is asked for.
package enum MCPTokenLifetimeChoice: String, CaseIterable, Identifiable, Sendable {
  case month, quarter, year, never

  package var id: String { rawValue }

  /// The server's default, so the sheet and the command line agree on what "default" is.
  package static let standard: MCPTokenLifetimeChoice = .quarter

  package var title: String {
    switch self {
    case .month: "30 days"
    case .quarter: "90 days"
    case .year: "1 year"
    case .never: "Does not expire"
    }
  }

  package var lifetime: MCPTokenLifetime {
    switch self {
    case .month: .days(30)
    case .quarter: .standard
    case .year: .days(365)
    case .never: .never
    }
  }
}

package struct MCPTokenDraft: Equatable, Sendable {
  package var name = ""
  package var allowsContacts = false
  /// Off unless chosen: seeing a photo is a separate decision from reading the text beside it.
  package var allowsAttachments = false
  package var allowsSending = false
  /// Off unless chosen: starting a chat and adding a person reach somebody new.
  package var allowsManagingChats = false
  package var lifetime = MCPTokenLifetimeChoice.standard
  /// Which chats it may use. The same draft the Edit sheet holds for an existing token,
  /// so the two cannot disagree about what a switched-on list with nothing ticked means.
  package var allowlist = MCPChatAllowlistDraft(restrictsChats: false, chats: [])

  /// The token setup mints: read-only, for the default lifetime, with no allowlist.
  package static let firstToken = MCPTokenDraft(name: "AI assistant")

  package var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  /// Why the token cannot be created yet, or nil when it can. The registry's own answer,
  /// asked early so the button is not a dead end with the reason behind it.
  package var problem: String? {
    do {
      _ = try MCPClientRegistry.validated(name: name)
      return nil
    } catch {
      return DiagnosticText.sentence(for: error)
    }
  }

  package var canCreate: Bool { problem == nil }

  /// What the token may do. Reading is always held.
  package var grants: Set<MCPGrant> {
    Self.grants(
      contacts: allowsContacts, attachments: allowsAttachments, sending: allowsSending,
      managingChats: allowsManagingChats)
  }

  /// The grants the switches stand for, here and on the Edit sheet. Reading is always held.
  package static func grants(
    contacts: Bool, attachments: Bool, sending: Bool, managingChats: Bool
  ) -> Set<MCPGrant> {
    var grants: Set<MCPGrant> = [.read]
    if contacts { grants.insert(.contacts) }
    if attachments { grants.insert(.attachments) }
    if sending { grants.insert(.send) }
    if managingChats { grants.insert(.chats) }
    return grants
  }

  /// The allowlist the server is asked to store (`MCPChatAllowlistDraft.allowedChats`).
  package var allowedChats: [String]? { allowlist.allowedChats }

  /// What to say under the send grant, given the service's Allow Sending switch.
  ///
  /// The grant is offered either way: a token is long-lived and the switch is one click, so
  /// refusing the grant while the switch is off would mean minting a second token later.
  /// What must not happen is someone granting it and expecting sends to work.
  package static func sendingNote(isSendingAllowed: Bool) -> String {
    isSendingAllowed
      ? "Allow Sending is on, so a token with this grant can send to existing chats."
      : "This grant does nothing until Allow Sending is also switched on for the MCP "
        + "Server. Both are needed before an assistant can send."
  }

  /// What to say under the chat management grant: what it reaches, and what it waits on.
  ///
  /// - Parameter restrictsChats: whether the token is kept to chosen chats, which may not start
  ///   one: a new chat is none of them.
  package static func managingChatsNote(isSendingAllowed: Bool, restrictsChats: Bool) -> String {
    let manages =
      "change who is in a group, rename, mute, pin and mark chats read, and make FaceTime links."
    let does =
      restrictsChats
      ? "In the chats chosen below, \(manages) It cannot start a chat while it is kept to those."
      : "Text people you have no chat with, \(manages) Starting a chat also needs the permission "
        + "to send."
    return isSendingAllowed ? does : does + " None of it works until Allow Sending is on."
  }
}
