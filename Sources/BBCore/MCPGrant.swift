//  MCPGrant
//  What one MCP access token may do, declared once for the two modules that read it.
//
//  The auth layer stores a token's grants and turns them into a principal's scopes; the MCP
//  module gates each tool on one. Neither may import the other, and two declarations joined
//  only by a string let a grant exist on one side and not the other: a token could then be
//  issued something no tool checks, or a tool gated on something no token can hold. So the
//  type is here, below both.
//
//  Two spellings, each fixed by what already reads it. The raw value is what an `mcp_client`
//  row stores and an audit record carries (`read`, `contacts`, `send`, `attachments`,
//  `chats`). `scopeName` is the scope string a principal holds and the documentation names (`messages:read`), which is how
//  a route describes a caller to the MCP module without either knowing the other's types.

import Foundation

package enum MCPGrant: String, Sendable, CaseIterable, Codable, Comparable, Hashable {
  /// Read chats and messages. Every token holds it.
  case read
  case contacts
  case send
  /// See the pictures attached to messages. Separate from `read` because a photo says more
  /// than the text beside it, so reading messages must not imply it.
  case attachments
  /// Start chats and manage them: who is in a group, its name, and read, pinned and muted.
  /// Separate from `send`, which reaches only chats that exist: this can reach somebody new.
  ///
  /// A new grant is declared last, so the order a row stores grants in is unchanged for
  /// every row written before it.
  case chats

  /// The scope string a principal holding this grant carries.
  package var scopeName: String {
    switch self {
    case .read: "messages:read"
    case .contacts: "contacts:read"
    case .send: "messages:write"
    case .attachments: "attachments:read"
    case .chats: "chats:write"
    }
  }

  /// The grant a scope string names, or nil for a scope no MCP token can be granted.
  package init?(scopeName: String) {
    guard let grant = Self.allCases.first(where: { $0.scopeName == scopeName }) else {
      return nil
    }
    self = grant
  }

  /// How the grant is named to a person.
  package var label: String {
    switch self {
    case .read: "Read chats and messages"
    case .contacts: "Look up contacts"
    case .send: "Send, edit and react to messages"
    case .attachments: "View photos and attachments"
    case .chats: "Start and manage chats"
    }
  }

  /// Whether what it allows changes something in Messages, which the Allow Sending switch and
  /// the sending rules then govern.
  package var changesMessages: Bool {
    switch self {
    case .send, .chats: true
    case .read, .contacts, .attachments: false
    }
  }

  /// Declaration order, which is also the order a row stores them in.
  package static func < (lhs: MCPGrant, rhs: MCPGrant) -> Bool {
    (allCases.firstIndex(of: lhs) ?? 0) < (allCases.firstIndex(of: rhs) ?? 0)
  }
}
