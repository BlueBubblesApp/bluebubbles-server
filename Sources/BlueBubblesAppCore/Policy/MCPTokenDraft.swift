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
  package var allowsSending = false
  package var lifetime = MCPTokenLifetimeChoice.standard
  /// Whether the token is confined to the chats in `chats`.
  package var restrictsChats = false
  /// The chats ticked, by GUID. Kept while `restrictsChats` is off, so switching the
  /// restriction off and on again does not lose the ticks.
  package var chats: Set<String> = []

  /// The token setup mints: read-only, for the default lifetime, with no allowlist.
  package static let firstToken = MCPTokenDraft(name: "AI assistant")

  package var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  /// Why the token cannot be created yet, or nil when it can. The server refuses the same
  /// two things; said here so the button is not a dead end with the reason behind it.
  package var problem: String? {
    if trimmedName.isEmpty { return "Give the token a name." }
    if trimmedName.count > MCPClientRegistry.maximumNameLength {
      return "A name can be at most \(MCPClientRegistry.maximumNameLength) characters."
    }
    return nil
  }

  package var canCreate: Bool { problem == nil }

  /// What the token may do. Reading is always held.
  package var grants: Set<MCPGrant> {
    var grants: Set<MCPGrant> = [.read]
    if allowsContacts { grants.insert(.contacts) }
    if allowsSending { grants.insert(.send) }
    return grants
  }

  /// The allowlist the server is asked to store: nil for none, and a list (possibly empty,
  /// which allows no chat) when the restriction is on. Sorted, so the same ticks always
  /// store the same row.
  package var allowedChats: [String]? {
    restrictsChats ? chats.sorted() : nil
  }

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
}
