# BBPersistence

Two databases with opposite rules. Full detail:
[`../../.claude/docs/database.md`](../../.claude/docs/database.md).

## `ReadOnlyDatabase`: `chat.db`

Apple's file, with Messages actively writing to it. **There is no write API, by construction**:
no `write`, no `execute`, no migrator, no accessor for the underlying queue. A writing statement
run inside `read` compiles and is refused by SQLite at runtime (`ChatDatabaseSafetyTests`).

That is structural rather than a flag because a flag is what fails: a `readonly: true` option can
be dropped, overridden or forgotten in a new code path, and nothing catches it until a user's
message history is corrupted, which is unrecoverable.

Do not add a write path, a raw-queue accessor, or a temporary escape hatch. **Checkpoint,
`VACUUM`, `ANALYZE`, `REINDEX` and temp indexes are all writes too**: several look harmless.

Four things that look like omissions or excess and are not:

- **`immutable` is deliberately unset**: it promises SQLite the file cannot change, which is
  false while Messages runs, and produces stale reads or corruption.
- **`chat_db_readers` defaults to 1**: one connection for `read`, not a pool. Lower memory on
  old hardware; raising it opens a `DatabasePool`.
- **`chat.db` has one more connection, the watch connection**, in both shapes, because
  `ServerComposition` opens it with `watchesForChanges: true`; the sticker store and the call
  log, which nothing ticks, do not (`ReadOnlyDatabaseWatchTests`). The change
  detector's reads (`ChangeFeed` in BBIMessage, through `readOnWatchConnection`) and
  `changeToken()` run on it, and no request does; the search indexer (`SearchFeed`)
  asks the same commit counter and highest ROWID there, both seeks. A request that needs the
  same full rows the detector hydrates reads them through `MessageReads` on `read`, the same
  statement on the other connection. A tick
  sharing the connection every request reads through queued behind whatever a client asked
  for, so one slow request delayed every new-message event; and `data_version` is only
  comparable on one connection. Keep a statement there a seek or a narrow page: it is paid
  twice a second.
- **A query whose result grows with the user's history takes a `LIMIT`.** There is no
  streaming read; `fetchAll` on an unbounded message query is how memory grows with the size
  of the user's history.

**Read every cell through `MappedRow`** (`MappedRow.swift`), never `row["x"]`, whose `try!`
ends the process on a cell that does not hold its column's type. It lives here, as
`IntrospectedSchema` does, because the call log is read from BBSystem, which cannot reach
BBIMessage: no query names a column it has not first seen in the file. `RowSubscriptPolicyTests`
scans every file holding a `ReadOnlyDatabase`.

**Never `SELECT *`.** Apple adds and removes columns per release (Sequoia removes
`message_processing_task`, which Sonoma has), so a vanished column takes the whole query with it.
Name every column and consult `BBIMessage/SchemaProfile.swift`.

## `AppDatabase`: `app.db`

Ours, read-write, GRDB, foreign keys on.

**A row read with raw SQL goes through `MappedRow` too**, as `mapRows(in: .appDatabase)`,
and a row missing a cell it cannot exist without is skipped. SQLite keeps a cell of any type
in any column, and the alerts and the auth-failure ring are restored at launch, so a trapping
read of one bad row is a server that cannot start. A record's throwing decode is the other
safe way. `RowSubscriptPolicyTests` scans every file that imports GRDB.

**`read` and `write` are the entire surface and the queue is not public.** There is deliberately
no `readSynchronously`: GRDB's async `read` requires a `Sendable` result, so a closure returning
`[Row]` silently resolves to the *synchronous* overload and blocks the caller while still reading
as `await`. Through `AppDatabase` that closure fails to compile instead. The five files that hold
a raw GRDB connection are listed in `ChatDatabaseSafetyTests`, and a sixth fails the build.

### Migrations

- **Append-only. Never edit a released migration.** Two installs on the same version would end up
  with different schemas and neither would know it.
- Rename a column via a *new* migration using `table.rename(column:to:)`.
- Add the migration and the model change in the same commit.

**A new table does NOT go in `AppDatabase`.** It goes in the module that owns it, as a
`SchemaContributor`; see `SchemaContributor.swift`. The module declares
`schemaNamespace` and registers migrations prefixed with it (`mymodule.createThing`);
the namespace is enforced, because identifiers are global across one `grdb_migrations`
table. Add the type to `AppSchema.contributors` in the composition root, **at the end**:
that list is the registration order and therefore the build order on a fresh install.

**A table an export carries is read and written by its owner, too.** If a section of a
server export holds a module's rows, that module declares an `ArchiveAccounting` beside its
`SchemaContributor`, naming every table its schema creates as carried or left out with a
reason. A section of row lists is an `ArchiveContributor` (`ContactsArchive` in BBContacts,
`AccessControlArchive` in BBAuth), which keeps the format of `ArchivedRow`; a section that is
one table as an array is an `ArchivedTable` (`InterfacesArchive` in BBAppStore, for webhooks,
scheduled messages, devices and client backups). Either way each row is decoded into the
owner's record before anything is written, and BBExport names none of those tables.

**An archive row is never the storage record.** A record's coding keys are its columns, so
encoding it makes a column rename a backup-format change. An `ArchiveRow` spells the
archive's keys as literals and maps to and from the record. A schema no section carries as
rows is listed table by table in `ServerExporter.unarchivedSchemas`.
`ArchiveContributionTests` fails a table or schema renamed, added or forgotten;
`ArchiveFormatTests` holds the table sections to a golden archive a released exporter wrote,
and their keys to `ExportManifest.currentSchemaVersion`.

**`AppDatabase` declares no tables at all.** Every one lives with its module:
`SettingsSchema` (BBSettings), `ContactsSchema` (BBContacts), `InterfacesSchema`
(BBAppStore), `AccessControlSchema` and `MCPClientSchema` (BBAuth), `MetricsSchema`
(BBAppStore).

The one exception is `registerTimestampRename`, which holds `normaliseTimestampColumnNames`:
a single released migration that renames columns across `device` (BBAppStore) and
`blocked_client`/`paired_client`/`auth_failure` (BBAuth). It cannot be split, because one
identifier is already recorded on every install and two new ones would both re-run. It
belongs to neither module, so it stays here and `migrate` registers it itself so no caller
can omit it. Each rename is guarded on the table existing: always true on a real database,
and what lets a single module's schema be stood up alone in its own tests.

**It has a fixed place, and a new migration goes after it.** A contributor registers the
migrations released before the rename in `registerSchemaBeforeTimestampRename`, which is
CLOSED (`AppDatabase.migrationsBeforeTimestampRename`; anything else there throws), and
everything else in `registerSchema`, which runs after the rename on every install. Appended
before it, a migration would see `first_seen` on a fresh install and `first_seen_at` on an
upgraded one.

`Tests/CompositionTests/SchemaContributionTests.swift` freezes the whole ordered sequence
and simulates an upgrade from before the move. If you change schema, it will tell you.
`Tests/CompositionTests/ReleasedMigrationTests.swift` applies the migrator one step at a time and
holds the schema each released step leaves to a recorded digest, so editing a released body
fails; a new migration appends its line. A step that only moves rows changes no digest.

### Naming (enforced by `Tests/CompositionTests/SchemaNamingTests.swift`)

Tables `snake_case` and singular. Columns `snake_case`, `_at` for event times, `_for` for
intended times, `is_` for booleans, `_count` for counts, `<table>_id` for foreign keys. New
tables use `id` for the primary key and `uuid` for a UUID that is not it.

**Column names leak onto the wire**: `blocked_client` is serialized field-for-field onto
`/api/v2/server/security/blocklist`.
