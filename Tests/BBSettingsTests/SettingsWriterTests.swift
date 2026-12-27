//  SettingsWriterTests
//  A change names the service that wrote each key, and keeps that through coalescing.
//
//  The writer is what lets the registry leave a service's own write out of what it routes to
//  that service. It has to survive the change stream, which merges what a slow follower has
//  not read yet: a merge that dropped writers would turn a service's own write back into an
//  edit (a restart loop), and one that kept a writer a person's edit had overtaken would
//  swallow the edit.

import BBPersistence
import BBSettings
import BBTestSupport
import Foundation
import GRDB
import Testing

@Suite("Settings change writers")
struct SettingsWriterTests {

  private let zrok = SettingsWriter("app.example.zrok")
  private let ngrok = SettingsWriter("app.example.ngrok")

  @Test("A write made as a service names it on every key it moved")
  func writeNamesItsWriter() async throws {
    let store = try await TestSettings.store()
    let change = try await store.write(as: zrok) { batch in
      try batch.set(Settings.socketPort, to: 4321)
      try batch.set(Settings.autoCaffeinate, to: true)
    }
    #expect(change.writer(of: Settings.socketPort.key) == zrok)
    #expect(change.writer(of: Settings.autoCaffeinate.key) == zrok)
  }

  @Test("A write made by anybody else names no writer")
  func anonymousWriteNamesNone() async throws {
    let store = try await TestSettings.store()
    let change = try await store.write { batch in try batch.set(Settings.socketPort, to: 4321) }
    #expect(change.writer(of: Settings.socketPort.key) == nil)
  }

  @Test("A service sees a change without the keys it wrote, and with everybody else's")
  func excludingOwnWrites() {
    let change = SettingsChange(
      changedKeys: ["a", "b", "c"], writers: ["a": zrok, "b": ngrok])
    let seen = change.excludingWrites(by: zrok)
    #expect(seen.changedKeys == ["b", "c"])
    #expect(seen.writer(of: "b") == ngrok)
  }

  @Test("A coalesced key keeps its writer only when both changes agree on it")
  func mergeKeepsAgreedWriters() {
    let first = SettingsChange(changedKeys: ["a", "b", "c"], writers: ["a": zrok, "b": zrok])
    let second = SettingsChange(changedKeys: ["a", "b", "d"], writers: ["a": zrok, "d": ngrok])
    let merged = first.merged(with: second)

    #expect(merged.changedKeys == ["a", "b", "c", "d"])
    // Both say zrok: still zrok's own write.
    #expect(merged.writer(of: "a") == zrok)
    // zrok, then somebody else: an edit, which is the side of the merge that restarts.
    #expect(merged.writer(of: "b") == nil)
    // Named by one side only: that side's answer.
    #expect(merged.writer(of: "c") == nil)
    #expect(merged.writer(of: "d") == ngrok)
  }

  @Test("A follower that read late gets the merged writers")
  func streamCoalescesWriters() async throws {
    let store = try await TestSettings.store()
    let changes = await store.changes()
    try await store.set(Settings.socketPort, to: 4321, as: zrok)
    try await store.set(Settings.autoCaffeinate, to: true)

    var iterator = changes.makeAsyncIterator()
    var seen = try #require(await iterator.next())
    if !seen.contains(Settings.autoCaffeinate.key) {
      seen = seen.merged(with: try #require(await iterator.next()))
    }
    #expect(seen.writer(of: Settings.socketPort.key) == zrok)
    #expect(seen.writer(of: Settings.autoCaffeinate.key) == nil)
  }
}

/// The string-keyed door is for the keys a manifest declares. A declared key goes through its
/// declaration, so its validator runs and its type tag is written.
@Suite("The string-keyed settings door")
struct DynamicKeyDoorTests {

  @Test("Writing a declared key through the door is refused, and stores nothing")
  func declaredKeyIsRefused() async throws {
    let store = try await TestSettings.store()
    // `socket_port` is an Int with a range; through the door it would be stored as a string
    // and never validated.
    await #expect(throws: SettingsError.self) {
      try await store.set("70000", forKey: Settings.socketPort.key)
    }
    #expect(await store.get(Settings.socketPort) == Settings.socketPort.defaultValue)
  }

  @Test("A batch with one declared key through the door applies none of it")
  func refusalIsAtomic() async throws {
    let store = try await TestSettings.store()
    await #expect(throws: SettingsError.self) {
      try await store.write { batch in
        batch.setDynamic("value", forKey: "app.example.service.field", isSecret: false)
        batch.setDynamic("", forKey: Settings.password.key, isSecret: true)
      }
    }
    #expect(await store.string(forKey: "app.example.service.field") == nil)
  }

  @Test("Removing a declared key through the door is refused")
  func declaredKeyRemovalIsRefused() async throws {
    let store = try await TestSettings.store()
    await #expect(throws: SettingsError.self) {
      try await store.remove(forKey: Settings.socketPort.key)
    }
  }

  @Test("A manifest's own key still goes through")
  func manifestKeyIsAccepted() async throws {
    let store = try await TestSettings.store()
    try await store.set("eu", forKey: "app.example.service.region")
    #expect(await store.string(forKey: "app.example.service.region") == "eu")
  }
}

/// `disabled_services` is declared now, and existing installs hold it as a plain string.
@Suite("disabled_services")
struct DisabledServicesSettingTests {

  private func storedRow(_ database: AppDatabase) async throws -> (json: String, tag: String)? {
    try await database.read { db in
      try Row.fetchOne(
        db, sql: "SELECT value, type_tag FROM setting WHERE key = ?",
        arguments: [Settings.disabledServices.key]
      ).map { (String(decoding: $0["value"] as Data, as: UTF8.self), $0["type_tag"] as String) }
    }
  }

  @Test("It is a declared setting")
  func isDeclared() {
    #expect(Settings.allKeys.contains("disabled_services"))
  }

  @Test("A row an existing install holds reads back, spaces and all")
  func readsAnExistingRow() async throws {
    let database = try AppDatabase.inMemory(contributors: [SettingsSchema.self])
    // Exactly the row the string-keyed writer stored: a JSON string under the `string` tag.
    try await database.write { db in
      try db.execute(
        sql: """
          INSERT INTO setting (key, value, type_tag, is_secret, updated_at)
          VALUES (?, ?, 'string', 0, ?)
          """,
        arguments: [
          Settings.disabledServices.key, Data(#""app.example.b, app.example.a""#.utf8), Date(),
        ])
    }
    let store = try await TestSettings.store(database: database)

    #expect(
      await store.get(Settings.disabledServices).identifiers == ["app.example.a", "app.example.b"])
  }

  @Test("What it writes is byte for byte what the string-keyed writer stored")
  func writesTheSameRow() async throws {
    let database = try AppDatabase.inMemory(contributors: [SettingsSchema.self])
    let store = try await TestSettings.store(database: database)
    try await store.set(Settings.disabledServices, to: ["app.example.b", "app.example.a"])

    let row = try #require(try await storedRow(database))
    #expect(row.json == #""app.example.a,app.example.b""#)
    #expect(row.tag == "string")
  }

  @Test("An empty override parses, because it is the documented way to switch everything on")
  func emptyOverrideParses() async throws {
    let store = try await TestSettings.store(
      commandLineValues: [Settings.disabledServices.key: ""])
    try await store.set(Settings.disabledServices, to: ["app.example.a"])
    #expect(await store.get(Settings.disabledServices).isEmpty)
  }
}
