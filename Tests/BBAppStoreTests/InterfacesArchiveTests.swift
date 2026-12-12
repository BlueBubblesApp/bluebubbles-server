//  InterfacesArchiveTests
//  The four table sections, read and written through `InterfacesArchive`, against a database
//  holding only this module's schema.
//
//  What the file a section writes looks like is `ArchiveFormatTests`' question, held to a
//  committed golden archive. These ask the owner's half: every field of a record survives the
//  trip through its archive row, a restore replaces the table rather than adding to it and
//  assigns fresh ids, and a row this version cannot read leaves the table as it was.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBPersistence
import Foundation
import GRDB
import Testing

@testable import BBAppStore

@Suite("Interfaces archive")
struct InterfacesArchiveTests {

  private func database() throws -> AppDatabase {
    try AppDatabase.inMemory(contributors: [InterfacesSchema.self])
  }

  private func encoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }

  private func decoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }

  private let moment = Date(timeIntervalSince1970: 1_767_225_600)

  @Test("Every field of every record survives its archive row")
  func rowsCarryEveryField() {
    let webhook = Webhook(
      id: 7, url: "https://hooks.example.com/a", events: #"["*"]"#, createdAt: moment,
      followRedirects: true, signingSecretRef: "webhook-signing-0001")
    let row = InterfacesArchive.WebhookRow(webhook)
    #expect(row.id == 7)
    #expect(row.record.id == nil, "a restored row is assigned a fresh id")
    #expect(row.record.url == webhook.url)
    #expect(row.record.events == webhook.events)
    #expect(row.record.createdAt == webhook.createdAt)
    #expect(row.record.followRedirects == webhook.followRedirects)
    #expect(row.record.signingSecretRef == webhook.signingSecretRef)

    let message = ScheduledMessage(
      id: 3, type: "send-message", payload: Data("{}".utf8), scheduledFor: moment,
      schedule: Data(#"{"type":"once"}"#.utf8), status: "failed", error: "BB test failure",
      sentAt: moment, createdAt: moment, firstScheduledFor: moment)
    let scheduled = InterfacesArchive.ScheduledMessageRow(message).record
    #expect(scheduled.id == nil)
    #expect(scheduled.type == message.type)
    #expect(scheduled.payload == message.payload)
    #expect(scheduled.scheduledFor == message.scheduledFor)
    #expect(scheduled.firstScheduledFor == message.firstScheduledFor)
    #expect(scheduled.schedule == message.schedule)
    #expect(scheduled.status == message.status)
    #expect(scheduled.error == message.error)
    #expect(scheduled.sentAt == message.sentAt)
    #expect(scheduled.createdAt == message.createdAt)

    let device = Device(
      id: 2, name: "Test Phone", identifier: "fcm-token-0001", lastActive: moment,
      supportedCodecs: #"["legacy-v1"]"#, publicKey: Data([1, 2]))
    let restored = InterfacesArchive.DeviceRow(device).record
    #expect(restored.id == nil)
    #expect(restored.name == device.name)
    #expect(restored.identifier == device.identifier)
    #expect(restored.lastActive == device.lastActive)
    #expect(restored.supportedCodecs == device.supportedCodecs)
    #expect(restored.publicKey == device.publicKey)

    let backup = Backup(
      id: 4, kind: "theme", name: "Test Theme", payload: Data("{}".utf8), createdAt: moment)
    let kept = InterfacesArchive.BackupRow(backup).record
    #expect(kept.id == nil)
    #expect(kept.kind == backup.kind)
    #expect(kept.name == backup.name)
    #expect(kept.payload == backup.payload)
    #expect(kept.createdAt == backup.createdAt)
  }

  @Test("A restore replaces the table, and the round trip gives back the same rows")
  func restoreReplaces() async throws {
    let source = try database()
    try await source.write { db in
      for url in ["https://hooks.example.com/a", "https://hooks.example.com/b"] {
        try Webhook(
          id: nil, url: url, events: #"["*"]"#, createdAt: moment, followRedirects: false
        ).insert(db)
      }
    }
    let table = InterfacesArchive.webhooks
    let encoder = encoder()
    let (data, count) = try await source.read { db in
      try table.export(from: db, encoder: encoder)
    }
    #expect(count == 2)

    let target = try database()
    try await target.write { db in
      try Webhook(
        id: nil, url: "https://hooks.example.com/stale", events: #"["*"]"#, createdAt: moment,
        followRedirects: true
      ).insert(db)
    }
    let decoder = decoder()
    let written = try await target.write { db in
      try table.restore(data, decoder: decoder, into: db)
    }
    #expect(written == 2)
    let urls = try await target.read { db in
      try String.fetchAll(db, sql: "SELECT url FROM webhook ORDER BY id")
    }
    #expect(urls == ["https://hooks.example.com/a", "https://hooks.example.com/b"])
  }

  @Test("A row missing a key the format requires refuses the section with the table as it was")
  func unreadableRowRefuses() async throws {
    let target = try database()
    try await target.write { db in
      try Backup(
        id: nil, kind: "theme", name: "Kept", payload: Data("{}".utf8), createdAt: moment
      ).insert(db)
    }
    // No `payload`: a backup without its document is not one this version can restore.
    let archive = Data(
      #"[{"created_at": "2026-01-01T00:00:00Z", "kind": "theme", "name": "Lost"}]"#.utf8)
    let table = InterfacesArchive.backups
    let decoder = decoder()
    await #expect(throws: (any Error).self) {
      _ = try await target.write { db in try table.restore(archive, decoder: decoder, into: db) }
    }
    let names = try await target.read { db in
      try String.fetchAll(db, sql: "SELECT name FROM backup")
    }
    #expect(names == ["Kept"])
  }

  @Test("The archive spells last_active_at whatever the record's property is called")
  func deviceKeyIsTheArchives() throws {
    #expect(InterfacesArchive.devices.keys.contains("last_active_at"))
    let row = InterfacesArchive.DeviceRow(
      Device(name: "Test Phone", identifier: "fcm-token-0001", lastActive: moment))
    let object = try JSONSerialization.jsonObject(with: encoder().encode(row)) as? [String: Any]
    #expect(object?["last_active_at"] != nil)
    #expect(object?["public_key"] == nil, "an absent value is left out, as the format has it")
  }
}
