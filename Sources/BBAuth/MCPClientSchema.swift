//  MCPClientSchema
//  The `mcp_client` table: one row per MCP access token, declared by the module that reads it.
//
//  A contributor of its own rather than more migrations on `AccessControlSchema`, because an
//  export's access-control section accounts for every table that schema creates
//  (`AccessControlArchive`), and a token is a credential this server issued to one assistant:
//  no export carries one, and the assistant is given a new token on the server it moves to.
//
//  The token itself is never stored. `token_hash` is its SHA-256, and `token_hint` the few
//  characters that let a person tell two rows apart; see `MCPAccessToken`.
//
//  See `docs/AUTH.md` and `docs/agents/database.md`.

import BBPersistence
import Foundation
import GRDB

package enum MCPClientSchema: SchemaContributor {

  package static let schemaNamespace = "mcp"

  package static func registerSchema(in migrator: inout DatabaseMigrator) {
    migrator.registerMigration("mcp.createClient") { db in
      try db.create(table: "mcp_client") { table in
        table.autoIncrementedPrimaryKey("id")
        table.column("name", .text).notNull()
        // Unique, and the only way a row is found from a request: the lookup is by the hash
        // of what was presented, never by anything the caller names.
        table.column("token_hash", .blob).notNull().unique()
        table.column("token_hint", .text).notNull()
        // The grants' raw values, comma-separated: `read`, `read,contacts`.
        table.column("grants", .text).notNull()
        // NULL for "no allowlist", otherwise a JSON array of chat GUIDs. The two are different
        // answers: an empty array allows no chat at all.
        table.column("allowed_chats", .text)
        table.column("created_at", .datetime).notNull()
        // NULL for a token that does not expire.
        table.column("expires_at", .datetime)
        table.column("last_used_at", .datetime)
        table.column("last_used_from", .text)
        table.column("revoked_at", .datetime)
      }
    }
    // Off for every row there was: a list made to confine sending goes on confining only that.
    migrator.registerMigration("mcp.limitClientReading") { db in
      try db.alter(table: "mcp_client") { table in
        table.add(column: "is_reading_limited", .boolean).notNull().defaults(to: false)
      }
    }
  }
}
