//  InterfacesSchema
//  The tables the interfaces layer owns, declared by the module that owns them.
//
//  `alert`, `device`, `webhook`, `scheduled_message` and `backup`: each one has its
//  repository in this target and had its `CREATE TABLE` in BBPersistence, two layers down.
//
//  Every identifier keeps its exact original spelling. These are rows in `grdb_migrations` on
//  every install in the field; renaming one would make it look unapplied and re-run
//  `CREATE TABLE` against a table that already exists. See
//  `SchemaContributor.legacyMigrationIdentifiers`.
//
//  `device.last_active` is renamed to `last_active_at` by `normaliseTimestampColumnNames`,
//  which is NOT here: it renames columns across this module and BBAuth in a single released
//  migration, so it stays in `AppDatabase`, which runs it after every migration registered
//  here and before anything in `registerSchema`. See `AppDatabase.registerTimestampRename`.
//
//  See `docs/agents/database.md`.

import BBCore
import BBPersistence
import Foundation
import GRDB

package enum InterfacesSchema: SchemaContributor {

  package static let schemaNamespace = "interfaces"

  /// All predate namespacing; see the file header.
  package static let legacyMigrationIdentifiers: Set<String> = [
    "createAlerts", "createDevices", "createWebhooks", "createScheduledMessages",
    "createBackups", "addAlertDurability",
  ]

  package static func registerSchemaBeforeTimestampRename(in migrator: inout DatabaseMigrator) {
    migrator.registerMigration("createAlerts") { db in
      try db.create(table: "alert") { table in
        table.autoIncrementedPrimaryKey("id")
        table.column("uuid", .text).notNull().unique()
        table.column("severity", .text).notNull()
        table.column("title", .text).notNull()
        table.column("body", .text).notNull()
        table.column("source", .text).notNull()
        table.column("diagnostics", .blob)
        table.column("dedupe_key", .text).indexed()
        table.column("occurrence_count", .integer).notNull().defaults(to: 1)
        table.column("created_at", .datetime).notNull()
        table.column("last_occurred_at", .datetime).notNull()
        table.column("read_at", .datetime)
        table.column("dismissed_at", .datetime)
      }
    }

    migrator.registerMigration("createDevices") { db in
      try db.create(table: "device") { table in
        table.autoIncrementedPrimaryKey("id")
        table.column("name", .text).notNull()
        table.column("identifier", .text).notNull().unique()
        table.column("last_active", .datetime)
        // Per-target codec negotiation. Null means legacy-v1.
        table.column("supported_codecs", .text)
        table.column("public_key", .blob)
      }
    }

    migrator.registerMigration("createWebhooks") { db in
      try db.create(table: "webhook") { table in
        table.autoIncrementedPrimaryKey("id")
        table.column("url", .text).notNull().unique()
        table.column("events", .text).notNull()
        table.column("created_at", .datetime).notNull()
      }
    }

    migrator.registerMigration("createScheduledMessages") { db in
      try db.create(table: "scheduled_message") { table in
        table.autoIncrementedPrimaryKey("id")
        table.column("type", .text).notNull()
        table.column("payload", .blob).notNull()
        table.column("scheduled_for", .datetime).notNull().indexed()
        table.column("schedule", .blob)
        table.column("status", .text).notNull()
        table.column("error", .text)
        table.column("sent_at", .datetime)
        table.column("created_at", .datetime).notNull()
      }
    }

    // Client-supplied blobs the server only stores and hands back: theme definitions and
    // settings bundles from the mobile app. Deliberately opaque; the server has no
    // reason to parse a client's theme, and parsing it would make every client-side
    // format change a server release.
    migrator.registerMigration("createBackups") { db in
      try db.create(table: "backup") { table in
        table.autoIncrementedPrimaryKey("id")
        // "theme" or "settings". Both live in one table because they differ only by
        // kind, and two identical tables would drift.
        table.column("kind", .text).notNull()
        table.column("name", .text).notNull()
        table.column("payload", .blob).notNull()
        table.column("created_at", .datetime).notNull()
        table.uniqueKey(["kind", "name"])
      }
    }

    // Appended, never edited into `createAlerts`: migrations are append-only, and an
    // install that already ran the original has to get this column by migrating rather
    // than by having history rewritten under it.
    //
    // Defaults to true because every alert raised before this existed was a fact rather
    // than a live condition as far as anything can now tell, and true is the reading that
    // keeps information rather than discarding it.
    migrator.registerMigration("addAlertDurability") { db in
      try db.alter(table: "alert") { table in
        table.add(column: "is_durable", .boolean).notNull().defaults(to: true)
      }
    }

    // The first date a recurring message was aimed at, which is what calendar arithmetic
    // has to count from. `scheduled_for` moves to the next occurrence every time the
    // message fires, so a series anchored only on it drifts: the 31st becomes the 28th in
    // February and stays the 28th forever after. Counted from here, it is the 31st again
    // in March. Backfilled from `scheduled_for` so a series that predates the column
    // anchors on the next date it already had, the best information there is.
    //
    // Namespaced, unlike everything above it: this is the first migration in this module
    // written after the seam existed. See `SchemaContributor.schemaNamespace`.
    migrator.registerMigration("interfaces.addScheduledMessageAnchor") { db in
      try db.alter(table: "scheduled_message") { table in
        table.add(column: "first_scheduled_for", .datetime)
      }
      try db.execute(sql: "UPDATE scheduled_message SET first_scheduled_for = scheduled_for")
    }

    // Whether a webhook's POST may follow a redirect. APPENDED, like everything else here:
    // registration order is the migration order, and slotting one in beside the `createWebhooks`
    // it extends would reorder the plan under every install that has already run past it.
    //
    // **Existing rows get `true` and new ones get `false`, and the asymmetry is the point.**
    // `URLSession` follows redirects by default, so every webhook registered before this
    // column existed has been following them; migrating them to `false` would change what a
    // working integration does on upgrade, which rule 1 forbids. A webhook created from here
    // on has made no such arrangement, so it starts at the safe setting — a 3xx from an
    // endpoint an operator approved can otherwise re-point the POST, message content and all,
    // at anything the server can reach, including loopback.
    //
    // The DDL default is what backfills the existing rows; it is never what a new row gets,
    // because `WebhookRepository` always writes the column explicitly.
    migrator.registerMigration("interfaces.addWebhookRedirectPolicy") { db in
      try db.alter(table: "webhook") { table in
        table.add(column: "follow_redirects", .boolean).notNull().defaults(to: true)
      }
    }
  }

  package static func registerSchema(in migrator: inout DatabaseMigrator) {
    // Connection-method alerts saved under the dedupe keys a method used before every key
    // moved under `proxy/<service id>/`. A method withdraws its alerts by that prefix, so a
    // row in an older shape is reloaded at start for its whole retention window and can
    // never be withdrawn: "ngrok has no auth token" outlives the tunnel connecting, and the
    // same condition recurring raises a second copy beside it.
    //
    // Each pattern is one of the five retired shapes, and none matches a key still written.
    // `proxy.tunnel_failed` and its siblings are `BBProxy` error codes raised as their own
    // dedupe keys; they are current, use `_`, and never carry a service id, so the patterns
    // are spelled from the service-id prefix rather than from `proxy.` alone. `GLOB`
    // rather than `LIKE`: it is case-sensitive and `_` is not a wildcard in it.
    migrator.registerMigration("interfaces.deleteRetiredProxyAlerts") { db in
      try db.execute(
        sql: """
          DELETE FROM alert
          WHERE dedupe_key GLOB 'proxy.app.bluebubbles.proxy.*'
             OR dedupe_key GLOB 'proxy.binary-missing.*'
             OR dedupe_key GLOB 'proxy.attention.*'
             OR dedupe_key GLOB 'proxy.gave-up.*'
             OR dedupe_key GLOB 'app.bluebubbles.proxy.*.address-not-saved'
          """)
    }

    // Backups saved before the save route stored only the request's `data`. Each row then
    // held the whole body, `{name, data}`, so every read handed a client its document one
    // level too deep. EVERY row written before this migration has that shape (the
    // validator required `data`, and nothing else writes the table but an export of it),
    // so a row with a `data` key is unwrapped without guessing whether it was meant.
    // A row whose bytes do not parse is left alone: the read path skips it already, and
    // deleting a client's document is not this migration's call.
    migrator.registerMigration("interfaces.unwrapBackupRequestBodies") { db in
      let rows = try Row.fetchAll(db, sql: "SELECT id, name, payload FROM backup")
      for row in rows {
        let id: Int64 = row["id"]
        let name: String = row["name"]
        let payload: Data = row["payload"]
        guard case .object(let body)? = try? JSONValue.parse(payload), let data = body["data"]
        else { continue }
        try db.execute(
          sql: "UPDATE backup SET payload = ? WHERE id = ?",
          arguments: [try Backup.document(data, named: name).serialize(), id])
      }
    }

    // The Keychain item that holds a webhook's signing secret, by reference. Never the secret
    // itself: `app.db` is a plain file that any process running as this user can read, and a
    // signing secret is exactly what lets someone forge a delivery to the receiver. See
    // `WebhookSigningKeyring`. Null means the webhook is unsigned, which is every row that
    // existed before this column did.
    migrator.registerMigration("interfaces.addWebhookSigningSecret") { db in
      try db.alter(table: "webhook") { table in
        table.add(column: "signing_secret_ref", .text)
      }
    }

    // The MCP access token whose assistant scheduled a message, which the scheduler asks
    // about again when the message is due. See `ScheduledMessage.mcpClientID`. Null means a
    // person or a client scheduled it, which is every row that existed before this column did.
    migrator.registerMigration("interfaces.addScheduledMessageAssistant") { db in
      try db.alter(table: "scheduled_message") { table in
        table.add(column: "mcp_client_id", .text)
      }
    }

    // Composite index backing due-message sweeps (`WHERE status = 'pending' AND scheduled_for <= ?`).
    migrator.registerMigration("interfaces.indexScheduledMessageStatusAndDate") { db in
      try db.create(
        index: "idx_scheduled_message_status_scheduled_for",
        on: "scheduled_message",
        columns: ["status", "scheduled_for"])
    }
  }
}
