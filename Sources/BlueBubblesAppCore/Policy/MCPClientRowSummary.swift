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

  package let id: Int64
  package let name: String
  package let hint: String
  package let status: MCPClientRecord.Status
  /// One short word per grant, in the order a row stores them.
  package let grants: [String]
  package let created: String
  package let expires: String
  package let lastUsed: String
  /// Nil for a token with no allowlist.
  package let allowlist: String?
  /// Whether the row offers to change what the token may do and which chats it may
  /// use: only for a token that still works. A revoked token refuses a change, and an expired
  /// one can do nothing it is given.
  package var canEdit: Bool { status == .active }

  /// A revoked token has nothing left to revoke.
  package var canRevoke: Bool { status != .revoked }

  package init(_ client: MCPClientRecord, now: Date) {
    id = client.id
    name = client.name
    hint = MCPAccessToken.prefix + client.tokenHint + "…"
    status = client.status(at: now)
    grants = client.grants.sorted().map(Self.word(for:))
    created = "Created \(HomeDashboard.relative(client.createdAt, to: now))"
    expires = Self.expiry(of: client, now: now)
    lastUsed = Self.lastUse(of: client, now: now)
    allowlist = client.allowedChats.map { Self.words(forChats: $0.count, of: client) }
  }

  /// The facts under the name, as one line.
  package var facts: String {
    ([created, expires, lastUsed] + (allowlist.map { [$0] } ?? [])).joined(separator: " · ")
  }

  /// What the list confines, for a token that has one. A list the token's grants give no use
  /// says only what is true of it: that every chat is read.
  private static func words(forChats count: Int, of client: MCPClientRecord) -> String {
    let chats = count.counted("chat")
    if client.limitsReading { return "Only \(chats)" }
    if client.grants.contains(.send) { return "Reads every chat, sends to \(chats)" }
    return client.grants.contains(.chats)
      ? "Reads every chat, changes \(chats)" : "Reads every chat"
  }

  package static func word(for grant: MCPGrant) -> String {
    switch grant {
    case .read: "read"
    case .contacts: "contacts"
    case .send: "send"
    case .attachments: "attachments"
    case .chats: "chats"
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

extension MCPClientRecord.Status {
  package var title: String { rawValue }

  package var tone: StatusTone {
    switch self {
    case .active: .good
    case .expired: .attention
    case .revoked: .informational
    }
  }
}
