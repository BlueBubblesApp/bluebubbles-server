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
//  row stores and an audit record carries (`read`, `contacts`, `send`). `scopeName` is the
//  scope string a principal holds and the documentation names (`messages:read`), which is how
//  a route describes a caller to the MCP module without either knowing the other's types.

import Foundation

package enum MCPGrant: String, Sendable, CaseIterable, Codable, Comparable, Hashable {
  /// Read chats and messages. Every token holds it.
  case read
  case contacts
  case send

  /// The scope string a principal holding this grant carries.
  package var scopeName: String {
    switch self {
    case .read: "messages:read"
    case .contacts: "contacts:read"
    case .send: "messages:write"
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
    case .send: "Send messages and reactions"
    }
  }

  /// Declaration order, which is also the order a row stores them in.
  package static func < (lhs: MCPGrant, rhs: MCPGrant) -> Bool {
    (allCases.firstIndex(of: lhs) ?? 0) < (allCases.firstIndex(of: rhs) ?? 0)
  }
}
