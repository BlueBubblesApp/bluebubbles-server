//  InterfacesArchive
//  The webhooks, scheduled messages, registered devices and client backups sections of a
//  server export, read and written by the module that owns their tables.
//
//  **Each section is an array of archive rows, never of the storage records.** A record's
//  coding keys are its columns, and `device.last_active` has already been renamed once by a
//  migration: written as records, that rename would have changed the device section's key
//  under every backup taken before it, and those backups would stop restoring. The archive
//  keys below are the ones the shipped format holds, spelled as literals so they cannot
//  follow a column; a rename changes `record` and `init(_:)` and nothing a file contains.
//  `ArchiveFormatTests` holds the keys to `ExportManifest.currentSchemaVersion` and the
//  bytes to a committed golden archive.
//
//  Decoding is as strict as the format: a key that is not optional here is required, so an
//  archive missing one refuses the section before anything is written. The `id` a row
//  carries is read and not restored: each row is inserted fresh and the database assigns it.
//
//  See `ArchivedTable` for the file format and `ArchiveAccounting` for the tables.

import BBPersistence
import Foundation
import GRDB

package enum InterfacesArchive: ArchiveAccounting {

  package static let schema: any SchemaContributor.Type = InterfacesSchema.self

  package static let archivedTables = [
    Webhook.databaseTableName, ScheduledMessage.databaseTableName, Device.databaseTableName,
    Backup.databaseTableName,
  ]

  package static let unarchivedTables: [String: String] = [
    "alert":
      "An alert is what happened to THIS server; restored onto another it would report "
      + "problems that machine never had, and its own conditions raise their own."
  ]

  package static let webhooks = ArchivedTable(
    table: Webhook.databaseTableName, rows: WebhookRow.self,
    read: { db in try Webhook.order(Column("id")).fetchAll(db).map(WebhookRow.init) },
    replace: { rows, db in try replace(Webhook.self, with: rows.map(\.record), in: db) })

  package static let scheduledMessages = ArchivedTable(
    table: ScheduledMessage.databaseTableName, rows: ScheduledMessageRow.self,
    read: { db in
      try ScheduledMessage.order(Column("scheduled_for").asc).fetchAll(db)
        .map(ScheduledMessageRow.init)
    },
    replace: { rows, db in
      try replace(ScheduledMessage.self, with: rows.map(\.record), in: db)
    })

  package static let devices = ArchivedTable(
    table: Device.databaseTableName, rows: DeviceRow.self,
    read: { db in try Device.order(Column("id")).fetchAll(db).map(DeviceRow.init) },
    replace: { rows, db in try replace(Device.self, with: rows.map(\.record), in: db) })

  /// Every kind a client has stored, including ones this version has never heard of: the
  /// server does not parse these documents, so it has no basis for leaving one out.
  package static let backups = ArchivedTable(
    table: Backup.databaseTableName, rows: BackupRow.self,
    read: { db in
      try Backup.order(Column("kind"), Column("name")).fetchAll(db).map(BackupRow.init)
    },
    replace: { rows, db in try replace(Backup.self, with: rows.map(\.record), in: db) })

  /// Empties `table` and inserts `records`, each with no `id`.
  private static func replace<Record: PersistableRecord>(
    _: Record.Type, with records: [Record], in db: Database
  ) throws {
    try Record.deleteAll(db)
    for record in records { try record.insert(db) }
  }

  // MARK: - Rows

  /// One `webhook` row as the archive holds it.
  struct WebhookRow: ArchiveRow, Equatable {
    typealias ArchiveKeys = CodingKeys

    var id: Int64?
    var url: String
    var events: String
    var createdAt: Date
    var followRedirects: Bool
    var signingSecretRef: String?

    /// The archive's keys. Frozen: see the file header.
    enum CodingKeys: String, CodingKey, CaseIterable {
      case id, url, events
      case createdAt = "created_at"
      case followRedirects = "follow_redirects"
      case signingSecretRef = "signing_secret_ref"
    }

    init(_ record: Webhook) {
      id = record.id
      url = record.url
      events = record.events
      createdAt = record.createdAt
      followRedirects = record.followRedirects
      signingSecretRef = record.signingSecretRef
    }

    var record: Webhook {
      Webhook(
        id: nil, url: url, events: events, createdAt: createdAt,
        followRedirects: followRedirects, signingSecretRef: signingSecretRef)
    }
  }

  /// One `scheduled_message` row as the archive holds it.
  struct ScheduledMessageRow: ArchiveRow, Equatable {
    typealias ArchiveKeys = CodingKeys

    var id: Int64?
    var type: String
    var payload: Data
    var scheduledFor: Date
    var firstScheduledFor: Date?
    var schedule: Data?
    var status: String
    var error: String?
    var sentAt: Date?
    var createdAt: Date

    /// The archive's keys. Frozen: see the file header.
    enum CodingKeys: String, CodingKey, CaseIterable {
      case id, type, payload, schedule, status, error
      case scheduledFor = "scheduled_for"
      case firstScheduledFor = "first_scheduled_for"
      case sentAt = "sent_at"
      case createdAt = "created_at"
    }

    init(_ record: ScheduledMessage) {
      id = record.id
      type = record.type
      payload = record.payload
      scheduledFor = record.scheduledFor
      firstScheduledFor = record.firstScheduledFor
      schedule = record.schedule
      status = record.status
      error = record.error
      sentAt = record.sentAt
      createdAt = record.createdAt
    }

    var record: ScheduledMessage {
      ScheduledMessage(
        id: nil, type: type, payload: payload, scheduledFor: scheduledFor, schedule: schedule,
        status: status, error: error, sentAt: sentAt, createdAt: createdAt,
        firstScheduledFor: firstScheduledFor)
    }
  }

  /// One `device` row as the archive holds it.
  struct DeviceRow: ArchiveRow, Equatable {
    typealias ArchiveKeys = CodingKeys

    var id: Int64?
    var name: String
    var identifier: String
    var lastActive: Date?
    var supportedCodecs: String?
    var publicKey: Data?

    /// The archive's keys. Frozen: see the file header. `last_active_at` is the key every
    /// archive holds, whatever the column is called.
    enum CodingKeys: String, CodingKey, CaseIterable {
      case id, name, identifier
      case lastActive = "last_active_at"
      case supportedCodecs = "supported_codecs"
      case publicKey = "public_key"
    }

    init(_ record: Device) {
      id = record.id
      name = record.name
      identifier = record.identifier
      lastActive = record.lastActive
      supportedCodecs = record.supportedCodecs
      publicKey = record.publicKey
    }

    var record: Device {
      Device(
        id: nil, name: name, identifier: identifier, lastActive: lastActive,
        supportedCodecs: supportedCodecs, publicKey: publicKey)
    }
  }

  /// One `backup` row as the archive holds it.
  struct BackupRow: ArchiveRow, Equatable {
    typealias ArchiveKeys = CodingKeys

    var id: Int64?
    var kind: String
    var name: String
    var payload: Data
    var createdAt: Date

    /// The archive's keys. Frozen: see the file header.
    enum CodingKeys: String, CodingKey, CaseIterable {
      case id, kind, name, payload
      case createdAt = "created_at"
    }

    init(_ record: Backup) {
      id = record.id
      kind = record.kind
      name = record.name
      payload = record.payload
      createdAt = record.createdAt
    }

    var record: Backup {
      Backup(id: nil, kind: kind, name: name, payload: payload, createdAt: createdAt)
    }
  }
}
