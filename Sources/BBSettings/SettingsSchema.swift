//  SettingsSchema
//  The `setting` table, declared by the module that owns it.
//
//  The migration identifier is `createSettings`, without the module namespace, because that
//  string is a row in `grdb_migrations` on every install in the field. See
//  `SchemaContributor.legacyMigrationIdentifiers`.
//
//  See `.claude/docs/database.md`.

import BBPersistence
import Foundation
import GRDB

/// `setting` belongs to BBSettings. `SettingsRepository` is the only thing that reads or writes it.
package enum SettingsSchema: SchemaContributor {

  package static let schemaNamespace = "settings"

  /// Predates namespacing; see the file header.
  package static let legacyMigrationIdentifiers: Set<String> = ["createSettings"]

  package static func registerSchemaBeforeTimestampRename(in migrator: inout DatabaseMigrator) {
    migrator.registerMigration("createSettings") { db in
      try db.create(table: "setting") { table in
        table.column("key", .text).primaryKey()
        table.column("value", .blob).notNull()
        table.column("type_tag", .text).notNull()
        table.column("is_secret", .boolean).notNull().defaults(to: false)
        table.column("updated_at", .datetime).notNull()
      }
    }
  }
}
