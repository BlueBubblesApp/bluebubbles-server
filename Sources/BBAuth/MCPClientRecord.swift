//  MCPClientRecord
//  An MCP access token as the server keeps it, what it grants, and how one is minted.
//
//  A token is the credential an AI assistant presents on the MCP route and nowhere else. It
//  is opaque, generated here and never accepted from a caller, which is the precondition for
//  storing it as a bare SHA-256: against 256 random bits one hash is as unbreakable as a
//  memory-hard KDF, and unlike a client secret this value is checked on every request.
//
//  See `docs/AUTH.md`.

import BBCore
import Crypto
import Foundation

extension MCPGrant {
  /// The scope a principal built from a token holding this grant carries, so the router's
  /// scope check and `AuthenticatedPrincipal.hasScope` need nothing new.
  package var scope: Scope {
    switch self {
    case .read: .messagesRead
    case .contacts: .contactsRead
    case .send: .messagesWrite
    }
  }
}

/// How long a new token lasts.
package enum MCPTokenLifetime: Sendable, Equatable {
  case days(Int)
  case never

  /// Ninety days: long enough that an assistant is not reconfigured every month, short enough
  /// that a token forgotten in a configuration file stops working on its own.
  package static let standard = MCPTokenLifetime.days(90)

  /// The longest a token that expires may last: ten years.
  package static let maximumDays = 3650

  func expiry(from now: Date) throws -> Date? {
    switch self {
    case .days(let days):
      guard (1...Self.maximumDays).contains(days) else {
        throw MCPClientError.lifetimeOutOfRange
      }
      return now.addingTimeInterval(TimeInterval(days) * 86_400)
    case .never:
      return nil
    }
  }
}

/// One row of `mcp_client`, without its hash: nothing outside the store has a use for it.
package struct MCPClientRecord: Sendable, Equatable, Identifiable {
  package let id: Int64
  package let name: String
  /// The first characters of the token after its prefix, so a person can tell which row a
  /// token in a configuration file belongs to. Not a credential: eight characters of the
  /// forty-three.
  package let tokenHint: String
  package let grants: Set<MCPGrant>
  /// The chats this token may send to, as chat GUIDs, or nil when it carries no allowlist.
  /// An empty list allows none. Compare through `ChatGUID`, never with `==`.
  package let allowedChats: [String]?
  package let createdAt: Date
  /// nil for a token that does not expire.
  package let expiresAt: Date?
  package let lastUsedAt: Date?
  /// The resolved client address of the last request. An address, so it is never logged.
  package let lastUsedFrom: String?
  package let revokedAt: Date?

  package init(
    id: Int64, name: String, tokenHint: String, grants: Set<MCPGrant>, allowedChats: [String]?,
    createdAt: Date, expiresAt: Date?, lastUsedAt: Date? = nil, lastUsedFrom: String? = nil,
    revokedAt: Date? = nil
  ) {
    self.id = id
    self.name = name
    self.tokenHint = tokenHint
    self.grants = grants
    self.allowedChats = allowedChats
    self.createdAt = createdAt
    self.expiresAt = expiresAt
    self.lastUsedAt = lastUsedAt
    self.lastUsedFrom = lastUsedFrom
    self.revokedAt = revokedAt
  }

  package var isRevoked: Bool { revokedAt != nil }

  package func isExpired(at now: Date) -> Bool {
    guard let expiresAt else { return false }
    return expiresAt <= now
  }

  /// The scopes a principal built from this row holds.
  package var scopes: Set<Scope> { Set(grants.map(\.scope)) }

  /// The principal's device identifier for this row: the row id, as text.
  package var deviceID: DeviceID { DeviceID(String(id)) }

  /// The row a principal's device identifier names, or nil for one that is not a row id.
  package static func id(from deviceID: DeviceID?) -> Int64? {
    deviceID.flatMap { Int64($0.rawValue) }
  }
}

/// The token's format, and the only place one is made or hashed.
package enum MCPAccessToken {

  /// Makes a leaked token recognizable to a secret scanner and to a person reading a file.
  package static let prefix = "bbmcp_"

  /// The scheme identifier a principal authenticated by a token carries.
  package static let schemeID = "mcp-token"

  static let randomByteCount = 32
  static let hintLength = 8

  /// A new token: the prefix and 256 bits from the system generator, base64url.
  ///
  /// Never takes a caller's value. The entropy is what makes `hash(of:)` a sound way to
  /// store it.
  static func generate() -> String {
    var generator = SystemRandomNumberGenerator()
    let bytes = (0..<randomByteCount).map { _ in UInt8.random(in: 0...255, using: &generator) }
    return prefix + Base64URL.encode(Data(bytes))
  }

  /// Whether `candidate` has the shape of a token, which says nothing about whether it is one.
  package static func isWellFormed(_ candidate: String) -> Bool {
    guard candidate.hasPrefix(prefix) else { return false }
    return Base64URL.decode(String(candidate.dropFirst(prefix.count)))?.count == randomByteCount
  }

  /// What a row stores in place of the token.
  static func hash(of token: String) -> Data {
    Data(SHA256.hash(data: Data(token.utf8)))
  }

  static func hint(of token: String) -> String {
    String(token.dropFirst(prefix.count).prefix(hintLength))
  }
}

/// Why a token could not be created.
package enum MCPClientError: BBError, Equatable {
  case nameMissing
  case nameTooLong(limit: Int)
  case lifetimeOutOfRange

  package var code: String {
    switch self {
    case .nameMissing: "mcp.client_name_missing"
    case .nameTooLong: "mcp.client_name_too_long"
    case .lifetimeOutOfRange: "mcp.client_lifetime_out_of_range"
    }
  }

  package var domain: Subsystem { .auth }

  package var title: String { "The access token could not be created" }

  package var body: String {
    switch self {
    case .nameMissing: "Give the token a name, such as the assistant that will use it."
    case .nameTooLong(let limit): "A token's name can be at most \(limit) characters."
    case .lifetimeOutOfRange:
      "A token lasts between 1 and \(MCPTokenLifetime.maximumDays) days, or does not expire."
    }
  }
}
