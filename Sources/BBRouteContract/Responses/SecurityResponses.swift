//  SecurityResponses
//  What the `/api/v2/server/security` routes answer with: the blocklist, the allowlist and
//  the recent authentication failures.
//
//  Every date is epoch milliseconds. A field the record does not have (`expires_at` on a
//  permanent block, `note` on an entry added without one, `address` on a failure whose client
//  could not be identified) is LEFT OUT rather than sent as `null`: that is the shape these
//  routes have always sent, and `is_permanent` is what a client branches on.

/// One blocked address.
package struct BlockedClientResponse: ResponseShape {
  package let id: String
  package let address: String
  package let reason: String
  package let failureCount: Int
  package let firstSeenAt: Int64
  package let lastSeenAt: Int64
  package let blockedAt: Int64
  package let isPermanent: Bool
  @OmittedWhenNil package var expiresAt: Int64?

  package init(
    id: String, address: String, reason: String, failureCount: Int, firstSeenAt: Int64,
    lastSeenAt: Int64, blockedAt: Int64, isPermanent: Bool, expiresAt: Int64?
  ) {
    self.id = id
    self.address = address
    self.reason = reason
    self.failureCount = failureCount
    self.firstSeenAt = firstSeenAt
    self.lastSeenAt = lastSeenAt
    self.blockedAt = blockedAt
    self.isPermanent = isPermanent
    self.expiresAt = expiresAt
  }

  package static let example = Self(
    id: "7068752C-7344-5988-9859-FDA2771005FA", address: "203.0.113.7",
    reason: "repeated authentication failures", failureCount: 12,
    firstSeenAt: 1_788_396_119_000, lastSeenAt: 1_788_396_180_000,
    blockedAt: 1_788_396_181_000, isPermanent: false, expiresAt: 1_788_399_781_000)

  package static let fieldDescriptions = [
    "id": "The entry's id, derived from the address: the `:id` the unblock route takes.",
    "address": "The client address that was blocked.",
    "reason": "Why it was blocked, as a sentence for a person.",
    "failure_count": "How many authentication failures it had when it was blocked.",
    "first_seen_at": "When its first failure was seen, in epoch milliseconds.",
    "last_seen_at": "When its latest failure was seen, in epoch milliseconds.",
    "blocked_at": "When the block began, in epoch milliseconds.",
    "is_permanent":
      "Whether the block never lifts on its own. Only an administrator sets one; every "
      + "automatic block expires.",
    "expires_at":
      "When the block lifts, in epoch milliseconds. Absent on a permanent block.",
  ]
}

/// One allowlisted address or CIDR block.
package struct AllowedClientResponse: ResponseShape {
  package let id: String
  package let cidr: String
  package let createdAt: Int64
  @OmittedWhenNil package var note: String?

  package init(id: String, cidr: String, createdAt: Int64, note: String?) {
    self.id = id
    self.cidr = cidr
    self.createdAt = createdAt
    self.note = note
  }

  package static let example = Self(
    id: "27CB5998-EFFD-5428-88E0-8A0360C9F984", cidr: "198.51.100.0/24",
    createdAt: 1_788_396_119_000, note: "office")

  package static let fieldDescriptions = [
    "id": "The entry's id, derived from the CIDR: the `:id` the removal route takes.",
    "cidr": "A literal address or a CIDR block. A request from inside it is never blocked.",
    "created_at": "When it was added, in epoch milliseconds.",
    "note": "What the person who added it wrote about it. Absent when they wrote nothing.",
  ]
}

/// One authentication failure.
package struct AuthFailureResponse: ResponseShape {
  package let id: String
  @OmittedWhenNil package var address: String?
  package let at: Int64
  package let path: String
  package let reason: String

  package init(id: String, address: String?, at: Int64, path: String, reason: String) {
    self.id = id
    self.address = address
    self.at = at
    self.path = path
    self.reason = reason
  }

  package static let example = Self(
    id: "6F1D2C3B-4A59-4E68-9D7C-1B2A3F4E5D60", address: "203.0.113.7",
    at: 1_788_396_119_000, path: "/api/v1/ping", reason: "wrong password")

  package static let fieldDescriptions = [
    "id": "The failure's own id.",
    "address":
      "The client address it came from. Absent when the address could not be established, "
      + "which is still worth knowing about.",
    "at": "When it happened, in epoch milliseconds.",
    "path": "The path the request asked for, without its query.",
    "reason": "Why the credential was refused, as a sentence for a person.",
  ]
}

extension ResponseDeclaration {
  /// What `GET server/security/blocklist` answers with.
  package static let securityListBlocked = Self.list(
    BlockedClientResponse.self,
    summary:
      "Every address blocked for repeated authentication failures, automatic and permanent.")

  /// What `DELETE server/security/blocklist` answers with.
  package static let securityClearBlocked = Self.empty(summary: "Nothing. The blocklist is empty.")

  /// What `DELETE server/security/blocklist/:id` answers with.
  package static let securityUnblock = Self.empty(
    summary: "Nothing. That entry is no longer blocked. An id that names no block is a 404.")

  /// What `GET server/security/allowlist` answers with.
  package static let securityListAllowed = Self.list(
    AllowedClientResponse.self, summary: "Every allowlisted address and CIDR block.")

  /// What `POST server/security/allowlist` answers with.
  package static let securityAllow = Self.object(
    AllowedClientResponse.self,
    summary:
      "The entry as stored. A value that is neither an address nor a CIDR block is refused "
      + "with a 400 rather than stored, because it would match nothing.")

  /// What `DELETE server/security/allowlist/:id` answers with.
  package static let securityDisallow = Self.empty(
    summary: "Nothing. That entry is no longer allowlisted. An id that names none is a 404.")

  /// What `GET server/security/failures` answers with.
  package static let securityRecentFailures = Self.list(
    AuthFailureResponse.self,
    summary:
      "The recent authentication failures, including those from addresses that are not "
      + "blocked, so an attack is visible before it trips anything.")
}
