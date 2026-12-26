//  MCPClientStore
//  The `mcp_client` table, read and written here and nowhere else.
//
//  A row is found from a request by the hash of the token presented and by nothing the caller
//  names, and it is read on EVERY request: that read is what makes a revocation take effect
//  at once rather than whenever a cache would have expired.
//
//  A revoked row is kept, not deleted. The audit log names a token by its row id, and a row
//  that vanished would leave those records naming nothing a person can look up.
//
//  See `docs/AUTH.md`.

import BBCore
import BBPersistence
import Foundation
import GRDB

package struct MCPClientStore: Sendable {

  private let database: AppDatabase

  package init(database: AppDatabase) {
    self.database = database
  }

  /// The columns a record is read from, in order. Never the hash.
  private static let recordColumns =
    "id, name, token_hint, grants, allowed_chats, is_reading_limited, created_at, expires_at, last_used_at, "
    + "last_used_from, revoked_at"

  /// What a new row is created from.
  struct NewClient: Sendable {
    let name: String
    let tokenHash: Data
    let tokenHint: String
    let grants: Set<MCPGrant>
    let allowedChats: [String]?
    let limitsReading: Bool
    let createdAt: Date
    let expiresAt: Date?
  }

  func insert(_ client: NewClient) async throws -> MCPClientRecord {
    let allowedChats = try client.allowedChats.map(Self.encode(chats:))
    return try await database.write { db in
      try db.execute(
        sql: """
          INSERT INTO mcp_client
            (name, token_hash, token_hint, grants, allowed_chats, is_reading_limited, created_at,
             expires_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?)
          """,
        arguments: [
          client.name, client.tokenHash, client.tokenHint, Self.encode(grants: client.grants),
          allowedChats, client.limitsReading, client.createdAt, client.expiresAt,
        ])
      return MCPClientRecord(
        id: db.lastInsertedRowID, name: client.name, tokenHint: client.tokenHint,
        grants: client.grants, allowedChats: client.allowedChats,
        limitsReading: client.limitsReading, createdAt: client.createdAt,
        expiresAt: client.expiresAt)
    }
  }

  /// Every token, newest first, revoked ones included.
  package func all() async throws -> [MCPClientRecord] {
    try await database.read { db in
      try Row.fetchAll(
        db, sql: "SELECT \(Self.recordColumns) FROM mcp_client ORDER BY created_at DESC, id DESC"
      ).map(MCPClientRecord.init(row:))
    }
  }

  /// The table, now and after every change to it.
  ///
  /// A token is minted from the app, the command line and setup, and its last use is written
  /// by the registry's debounce, so a screen listing tokens has nothing to react to unless
  /// it follows the table. The first element is the current table. A plain stream rather
  /// than GRDB's own sequence type, so a follower does not import GRDB.
  package func changes() -> AsyncThrowingStream<[MCPClientRecord], any Error> {
    database.changes { db in
      try Row.fetchAll(
        db, sql: "SELECT \(Self.recordColumns) FROM mcp_client ORDER BY created_at DESC, id DESC"
      ).map(MCPClientRecord.init(row:))
    }
  }

  package func client(id: Int64) async throws -> MCPClientRecord? {
    try await database.read { db in
      try Row.fetchOne(
        db, sql: "SELECT \(Self.recordColumns) FROM mcp_client WHERE id = ?", arguments: [id]
      ).map(MCPClientRecord.init(row:))
    }
  }

  /// The row whose token hashes to `tokenHash`, with the hash as stored so the caller can
  /// compare it in constant time.
  func client(tokenHash: Data) async throws -> (record: MCPClientRecord, storedHash: Data)? {
    try await database.read { db in
      guard
        let row = try Row.fetchOne(
          db,
          sql: "SELECT \(Self.recordColumns), token_hash FROM mcp_client WHERE token_hash = ?",
          arguments: [tokenHash])
      else { return nil }
      return (try MCPClientRecord(row: row), try row.decode(Data.self, forColumn: "token_hash"))
    }
  }

  /// What `revoke` found: the row as it now is, and whether this call is what revoked it.
  struct Revocation: Sendable {
    let client: MCPClientRecord
    /// False for a row that was already revoked, which keeps its first date.
    let changed: Bool
  }

  /// Marks a token revoked. A row already revoked keeps its first date.
  ///
  /// Whether the row moved is read from the update itself, inside the one write, so two
  /// revokes of one token cannot both be told they were the one that did it.
  ///
  /// - Returns: nil when no row has that id.
  func revoke(id: Int64, at now: Date) async throws -> Revocation? {
    try await database.write { db in
      try db.execute(
        sql: "UPDATE mcp_client SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL",
        arguments: [now, id])
      let changed = db.changesCount > 0
      return try Row.fetchOne(
        db, sql: "SELECT \(Self.recordColumns) FROM mcp_client WHERE id = ?", arguments: [id]
      ).map { Revocation(client: try MCPClientRecord(row: $0), changed: changed) }
    }
  }

  /// What a token may be changed to after it is minted. A nil field is left as it is.
  struct Edit: Sendable {
    /// The new grants, or nil to keep them.
    var grants: Set<MCPGrant>?
    /// The new chat allowlist, or nil to keep it. `.some(nil)` removes the list.
    var allowedChats: [String]??
    /// Whether the list confines reading too, or nil to keep it. Removing the list clears it.
    var limitsReading: Bool?
  }

  /// What `update` found: the row as it now is, and which of its fields this call changed.
  struct EditOutcome: Sendable {
    let client: MCPClientRecord
    /// False for grants that already read this way, and for a revoked row.
    let grantsChanged: Bool
    /// False for a list that already read this way, and for a revoked row.
    let allowlistChanged: Bool
  }

  /// Changes what a token may do, and which chats it may send to, in one write.
  ///
  /// Each comparison is the stored text's, inside the write, so two writes of one value
  /// cannot both be told they changed it, and a grant and a list changed together are never
  /// seen half done. A revoked row is left alone: nothing it allows can happen any more, and
  /// the audit log should not record a change that changed nothing.
  ///
  /// - Returns: nil when no row has that id.
  func update(id: Int64, _ edit: Edit) async throws -> EditOutcome? {
    let grants = edit.grants.map(Self.encode(grants:))
    let chats = try edit.allowedChats.map { try $0.map(Self.encode(chats:)) }
    return try await database.write { db in
      var grantsChanged = false
      if let grants {
        try db.execute(
          sql: """
            UPDATE mcp_client SET grants = ?
            WHERE id = ? AND revoked_at IS NULL AND grants IS NOT ?
            """,
          arguments: [grants, id, grants])
        grantsChanged = db.changesCount > 0
      }
      var allowlistChanged = false
      if let chats {
        try db.execute(
          sql: """
            UPDATE mcp_client SET allowed_chats = ?
            WHERE id = ? AND revoked_at IS NULL AND allowed_chats IS NOT ?
            """,
          arguments: [chats, id, chats])
        allowlistChanged = db.changesCount > 0
      }
      if let limits = edit.allowedChats == .some(nil) ? false : edit.limitsReading {
        try db.execute(
          sql: """
            UPDATE mcp_client SET is_reading_limited = ?
            WHERE id = ? AND revoked_at IS NULL AND is_reading_limited IS NOT ?
            """,
          arguments: [limits, id, limits])
        allowlistChanged = allowlistChanged || db.changesCount > 0
      }
      return try Row.fetchOne(
        db, sql: "SELECT \(Self.recordColumns) FROM mcp_client WHERE id = ?", arguments: [id]
      ).map {
        EditOutcome(
          client: try MCPClientRecord(row: $0), grantsChanged: grantsChanged,
          allowlistChanged: allowlistChanged)
      }
    }
  }

  /// A token's last use: when, and from which resolved address.
  struct Use: Sendable, Equatable {
    let at: Date
    let from: String?
  }

  func recordUses(_ uses: [Int64: Use]) async throws {
    guard !uses.isEmpty else { return }
    try await database.write { db in
      for (id, use) in uses {
        try db.execute(
          sql: "UPDATE mcp_client SET last_used_at = ?, last_used_from = ? WHERE id = ?",
          arguments: [use.at, use.from, id])
      }
    }
  }

  // MARK: - Column encodings

  static func encode(grants: Set<MCPGrant>) -> String {
    grants.sorted().map(\.rawValue).joined(separator: ",")
  }

  /// A grant this version does not know is dropped rather than refusing the row: a token
  /// written by a newer build keeps the grants this one understands and gains none.
  static func decode(grants text: String) -> Set<MCPGrant> {
    Set(text.split(separator: ",").compactMap { MCPGrant(rawValue: String($0)) })
  }

  static func encode(chats: [String]) throws -> String {
    String(decoding: try JSONEncoder().encode(chats), as: UTF8.self)
  }

  static func decode(chats text: String?) throws -> [String]? {
    guard let text else { return nil }
    return try JSONDecoder().decode([String].self, from: Data(text.utf8))
  }
}

extension MCPClientRecord {

  /// An `mcp_client` row. Each column is decoded, which throws on a value of the wrong kind
  /// rather than trapping on it.
  ///
  /// An allowlist that cannot be read THROWS and is never taken as "no allowlist": the absent
  /// reading is the wider one, and a damaged row must not widen what a token may send to.
  init(row: Row) throws {
    self.init(
      id: try row.decode(Int64.self, forColumn: "id"),
      name: try row.decode(String.self, forColumn: "name"),
      tokenHint: try row.decode(String.self, forColumn: "token_hint"),
      grants: MCPClientStore.decode(grants: try row.decode(String.self, forColumn: "grants")),
      allowedChats: try MCPClientStore.decode(
        chats: try row.decode(String?.self, forColumn: "allowed_chats")),
      limitsReading: try row.decode(Bool.self, forColumn: "is_reading_limited"),
      createdAt: try row.decode(Date.self, forColumn: "created_at"),
      expiresAt: try row.decode(Date?.self, forColumn: "expires_at"),
      lastUsedAt: try row.decode(Date?.self, forColumn: "last_used_at"),
      lastUsedFrom: try row.decode(String?.self, forColumn: "last_used_from"),
      revokedAt: try row.decode(Date?.self, forColumn: "revoked_at"))
  }
}
