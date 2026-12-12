//  MCPClientRowSummary
//  What one access token's row says: whether it still works, and the facts beside its name.
//
//  Off the view, and taking `now`, so a token that lapsed on the clock reads as expired on
//  the page without the page holding a clock. Never the token: the server keeps only its
//  hash, and the hint is the part of it a person can match against a configuration file.

import BBAuth
import BBCore
import Foundation

package struct MCPClientRowSummary: Equatable, Identifiable {

  /// Whether the token still authenticates.
  package enum Status: Equatable {
    case active, expired, revoked

    package var title: String {
      switch self {
      case .active: "active"
      case .expired: "expired"
      case .revoked: "revoked"
      }
    }

    package var tone: StatusTone {
      switch self {
      case .active: .good
      case .expired: .attention
      case .revoked: .informational
      }
    }
  }

  package let id: Int64
  package let name: String
  package let hint: String
  package let status: Status
  /// One short word per grant, in the order a row stores them.
  package let grants: [String]
  package let created: String
  package let expires: String
  package let lastUsed: String
  /// Nil for a token with no allowlist.
  package let allowlist: String?

  /// Revoked wins over expired: a person revoked it, which is the more useful thing to say.
  package static func status(of client: MCPClientRecord, now: Date) -> Status {
    if client.isRevoked { return .revoked }
    return client.isExpired(at: now) ? .expired : .active
  }

  /// A revoked token has nothing left to revoke.
  package var canRevoke: Bool { status != .revoked }

  package init(_ client: MCPClientRecord, now: Date) {
    id = client.id
    name = client.name
    hint = MCPAccessToken.prefix + client.tokenHint + "…"
    status = Self.status(of: client, now: now)
    grants = client.grants.sorted().map(Self.word(for:))
    created = "Created \(HomeDashboard.relative(client.createdAt, to: now))"
    expires = Self.expiry(of: client, now: now)
    lastUsed = Self.lastUse(of: client, now: now)
    allowlist = client.allowedChats.map { "Only \($0.count.counted("chat"))" }
  }

  /// The facts under the name, as one line.
  package var facts: String {
    ([created, expires, lastUsed] + (allowlist.map { [$0] } ?? [])).joined(separator: " · ")
  }

  package static func word(for grant: MCPGrant) -> String {
    switch grant {
    case .read: "read"
    case .contacts: "contacts"
    case .send: "send"
    }
  }

  /// When, and from which address: a token used from somewhere unexpected is the first
  /// sign that it leaked. The address is shown here and never logged.
  private static func lastUse(of client: MCPClientRecord, now: Date) -> String {
    guard let lastUsedAt = client.lastUsedAt else { return "Never used" }
    let when = "Last used \(HomeDashboard.relative(lastUsedAt, to: now))"
    return client.lastUsedFrom.map { "\(when) from \($0)" } ?? when
  }

  private static func expiry(of client: MCPClientRecord, now: Date) -> String {
    guard let expiresAt = client.expiresAt else { return "Does not expire" }
    let when = HomeDashboard.relative(expiresAt, to: now)
    return client.isExpired(at: now) ? "Expired \(when)" : "Expires \(when)"
  }

  /// What the confirmation says before a token is revoked.
  package static func revokeWarning(name: String) -> String {
    "The assistant using \u{201C}\(name)\u{201D} stops working at once, and the token cannot "
      + "be restored. Create a new one to connect it again."
  }
}
