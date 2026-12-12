//  ContactsSchema
//  The contact index tables, declared by the module that owns them.
//
//  Both migration identifiers keep their exact original spelling: `createContactIndex` and `addContactAddressRawAndAccount` are
//  rows in `grdb_migrations` on every install in the field, so renaming either would make it
//  look unapplied and re-run `CREATE TABLE` against tables that already exist. See
//  `SchemaContributor.legacyMigrationIdentifiers`.
//
//  The BBAuth/BBInterfaces tables cannot be contributed this way, for one reason:
//  `normaliseTimestampColumnNames` (a single released migration) renames columns across
//  `device`, `blocked_client`, `paired_client` and `auth_failure` at once, and a released
//  migration cannot be split. It touches nothing here.
//
//  See `.claude/docs/database.md`.

import BBPersistence
import Foundation
import GRDB

/// `contact` and `contact_address` belong to BBContacts. `ContactIndex` is the only thing
/// that reads or writes them.
package enum ContactsSchema: SchemaContributor {

  package static let schemaNamespace = "contacts"

  /// Both predate namespacing; see the file header.
  package static let legacyMigrationIdentifiers: Set<String> = [
    "createContactIndex", "addContactAddressRawAndAccount",
  ]

  package static func registerSchemaBeforeTimestampRename(in migrator: inout DatabaseMigrator) {
    migrator.registerMigration("createContactIndex") { db in
      // Contacts merged from macOS Contacts, Google and the local table into ONE
      // indexed table, resolved once at index time rather than per request.
      try db.create(table: "contact") { table in
        table.column("id", .text).primaryKey()
        table.column("source", .integer).notNull()
        table.column("first_name", .text)
        table.column("last_name", .text)
        table.column("display_name", .text)
        table.column("nickname", .text)
        table.column("birthday", .text)
        table.column("external_id", .text).indexed()
        table.column("updated_at", .datetime).notNull()
      }

      try db.create(table: "contact_address") { table in
        table.column("normalized", .text).notNull()
        // The normalized address REVERSED. SQLite can range-scan a prefix but not a
        // suffix, and the match we need is "ends with these N digits", so we store
        // it backwards and the suffix match becomes a prefix range on the index.
        table.column("reversed", .text).notNull()
        table.column("kind", .integer).notNull()
        table.column("contact_id", .text)
          .notNull()
          .references("contact", onDelete: .cascade)
        table.primaryKey(["normalized", "contact_id"])
      }

      // THE index that matters. It turns the "last N digits" phone match from four
      // full scans over a map rebuilt per call into four indexed range probes, and
      // that lookup runs once per handle during message serialization.
      try db.create(
        index: "idx_contact_address_reversed", on: "contact_address", columns: ["reversed"]
      )
    }

    migrator.registerMigration("addContactAddressRawAndAccount") { db in
      // The stored `normalized` address is lossy by design: it strips everything that
      // is not alphanumeric so that "+1 (555) 010-1234" and "5550101234" collide on
      // lookup. `raw` keeps what was actually entered, so a read does not hand the
      // stripped form back: `person.name@example.com` as `personnameexamplecom`.
      //
      // Nullable with no backfill because there is nothing to backfill FROM. Existing
      // rows read as they did before until the next re-index rewrites them.
      try db.alter(table: "contact_address") { table in
        table.add(column: "raw", .text)
      }

      // Which account in Contacts a record synced from: iCloud, Google, on this Mac.
      // Distinct from `source`, which says only "address book" vs "our own API" and is
      // frozen into the wire format as db/api.
      try db.alter(table: "contact") { table in
        table.add(column: "account_kind", .text)
        table.add(column: "account_name", .text)
      }
    }

    migrator.registerMigration("contacts.addContactSearchHaystack") { db in
      // What a search matches against, folded once at index time; see `ContactSearchText`.
      //
      // Stored rather than computed per query because the alternative is the whole address
      // book read into the app so a substring can be scanned in memory, which is both the
      // memory cost and the reason such a list cannot be paged.
      //
      // NOT backfilled, and nullable for that reason: the haystack contains the FORMATTED
      // addresses, and formatting needs the raw address, which older rows may not have
      // stored. It is written on the next index of each contact, and until then `search`
      // falls back to the name and address columns, so nobody's contacts become unfindable
      // while they wait for a re-index.
      try db.alter(table: "contact") { table in
        table.add(column: "search_haystack", .text)
      }
    }

    migrator.registerMigration("contacts.addContactEnablement") { db in
      // Which contacts the user has switched OFF, as its own table rather than a column on
      // `contact`, and that is the whole design of this feature.
      //
      // A contact that leaves the address book has its row deleted by the next index pass,
      // and one that comes back is inserted as new, so a column would lose the choice across
      // that round trip. This table is keyed on the contact id, which is stable
      // (`addressBookPrefix` + `CNContact.identifier`, the Contacts framework's own persistent
      // identifier), and deliberately carries NO foreign key: a cascade would be the same bug
      // wearing a constraint.
      //
      // It stores only what is switched OFF. Absence means enabled, which is the default the
      // feature is specified to have, and it keeps the table the size of the exceptions rather
      // than the size of the address book.
      try db.create(table: "contact_disabled") { table in
        table.column("contact_id", .text).primaryKey()
        table.column("disabled_at", .datetime).notNull()
      }
    }
  }

  package static func registerSchema(in migrator: inout DatabaseMigrator) {
    migrator.registerMigration("contacts.indexAddressesByContact") { db in
      // The address table's primary key is `(normalized, contact_id)`, which answers "who
      // has this address" and nothing keyed the other way. Every read of a contact's own
      // addresses (hydrating a page, sorting by phone or email) and every cascade from a
      // deleted contact scanned the whole table, once per contact. Deleting the contacts a
      // client uploaded is one statement over tens of thousands of rows on an index that
      // has been through a duplicating sync, and unindexed it holds the one write
      // connection for as long as that many full scans take.
      try db.create(
        index: "idx_contact_address_contact_id", on: "contact_address", columns: ["contact_id"]
      )
    }

    migrator.registerMigration("contacts.addContactChangeTracking") { db in
      // What lets a client keep a copy of the contact list and ask only for what moved.
      //
      // `content_hash` is a digest of everything a contact serializes, so an index pass can
      // tell a contact that changed from one it merely read again; `updated_at` is only a
      // change marker when a write that changes nothing leaves it alone. `has_avatar` is the
      // address book's own "an image exists" flag, which costs no image read. `avatar_hash`
      // names the picture a client uploaded for a contact it created, by the digest of its
      // bytes; the bytes are a file (`ContactAvatarStore`), never a column, so a row on the
      // name-lookup path stays the size of a name.
      //
      // Nullable and not backfilled: a row written before this has no digest, which reads as
      // "changed" on the next pass and is correct exactly once.
      try db.alter(table: "contact") { table in
        table.add(column: "content_hash", .text)
        table.add(column: "has_avatar", .boolean).notNull().defaults(to: false)
        table.add(column: "avatar_hash", .text)
      }
    }

    migrator.registerMigration("contacts.requireContactID") { db in
      // `contact.id` NOT NULL. `createContactIndex` declared it `TEXT PRIMARY KEY`, which
      // SQLite lets hold NULL (only an INTEGER primary key cannot), so a row with no
      // identity could be written, by a restore or by anything else, and every read of the
      // index assumes one: a contact listing that met such a row ended the process.
      //
      // SQLite cannot add a constraint to a column in place, so this is the rebuild its
      // documentation gives: create the new shape, copy, drop, rename. The shape is the table
      // as the migrations above leave it, column for column and in the same order, with the
      // constraint added. GRDB runs a migration with foreign-key enforcement deferred to its
      // end, which is what lets `contact` be dropped without cascading through
      // `contact_address`, and checks every reference before it commits.
      //
      // A row with no id is deleted first. It names nobody: no address can refer to it (an
      // address's `contact_id` is NOT NULL) and nothing looks a contact up by NULL.
      try db.execute(sql: "DELETE FROM contact WHERE id IS NULL")
      try db.create(table: "contact_requiring_id") { table in
        table.column("id", .text).notNull().primaryKey()
        table.column("source", .integer).notNull()
        table.column("first_name", .text)
        table.column("last_name", .text)
        table.column("display_name", .text)
        table.column("nickname", .text)
        table.column("birthday", .text)
        table.column("external_id", .text)
        table.column("updated_at", .datetime).notNull()
        table.column("account_kind", .text)
        table.column("account_name", .text)
        table.column("search_haystack", .text)
        table.column("content_hash", .text)
        table.column("has_avatar", .boolean).notNull().defaults(to: false)
        table.column("avatar_hash", .text)
      }
      let columns = """
        id, source, first_name, last_name, display_name, nickname, birthday, external_id,
        updated_at, account_kind, account_name, search_haystack, content_hash, has_avatar,
        avatar_hash
        """
      try db.execute(
        sql: "INSERT INTO contact_requiring_id (\(columns)) SELECT \(columns) FROM contact")
      try db.drop(table: "contact")
      try db.rename(table: "contact_requiring_id", to: "contact")
      // The index `createContactIndex` declared went with the old table; same name.
      try db.create(index: "contact_on_external_id", on: "contact", columns: ["external_id"])
    }
  }
}
