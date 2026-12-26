//  SettingsCommitFailureTests
//  What a write that fails leaves behind: the Keychain as it was, the stored rows as they
//  were, and nobody told that anything moved.
//
//  A write touches two stores that cannot share a transaction, so a failure in either has to
//  be undone in the other. The failures this pins are the quiet ones: a staged secret left in
//  the Keychain after its row was refused (a marker row saying nothing is stored while a
//  credential sits there), an existing secret DELETED by a rollback that could not read what
//  it was replacing, an in-memory view that reports a value the database refused, and a
//  change or audit record announcing a write that did not happen.
//
//  Every failure is forced through the `SecretStore` seam, or by taking the `setting` table
//  away from under the store, which is the one way to make the SQLite half refuse without a
//  second database writer.

import BBPersistence
import BBSettings
import BBTestSupport
import Foundation
import GRDB
import Testing

/// A Keychain whose refusals are scripted per key and per operation.
private final class ScriptedSecretStore: SecretStore, @unchecked Sendable {

  struct Refused: Error, Equatable {
    let operation: String
    let key: String
  }

  private let lock = NSLock()
  private var storage: [String: String] = [:]
  private var refusing: Set<String> = []
  /// After the first refusal, every later write and delete is refused too: a Keychain that
  /// has just locked refuses the rollback as well as the write.
  private var locksAfterFirstRefusal = false
  private var locked = false

  func refuse(_ operation: String, of key: String) {
    lock.withLock { _ = refusing.insert("\(operation)|\(key)") }
  }

  func lockAfterFirstRefusal() {
    lock.withLock { locksAfterFirstRefusal = true }
  }

  /// What the Keychain holds, read without going through the scripted refusals.
  func peek(_ key: String) -> String? {
    lock.withLock { storage[key] }
  }

  private func check(_ operation: String, _ key: String) throws {
    try lock.withLock {
      if locked && operation != "get" { throw Refused(operation: operation, key: key) }
      if refusing.contains("\(operation)|\(key)") {
        if locksAfterFirstRefusal { locked = true }
        throw Refused(operation: operation, key: key)
      }
    }
  }

  func get(_ key: String) throws -> String? {
    try check("get", key)
    return peek(key)
  }

  func set(_ key: String, value: String) throws {
    try check("set", key)
    lock.withLock { storage[key] = value }
  }

  func delete(_ key: String) throws {
    try check("delete", key)
    lock.withLock { storage[key] = nil }
  }
}

/// Every audit record the store hands over, in order.
private final class RecordingWriteObserver: SettingsWriteObserving, @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [SettingsWriteRecord] = []

  func settingsDidChange(_ record: SettingsWriteRecord) {
    lock.withLock { stored.append(record) }
  }

  var records: [SettingsWriteRecord] { lock.withLock { stored } }
}

@Suite("A failed settings write leaves nothing behind")
struct SettingsCommitFailureTests {

  private let originalPassword = "originalpassword"
  private let replacementPassword = "replacementpassword"
  private let dynamicKey = "app.bluebubbles.test.token"

  private struct Harness {
    let database: AppDatabase
    let secrets: ScriptedSecretStore
    let store: SettingsStore
    let observer: RecordingWriteObserver
  }

  private func harness() async throws -> Harness {
    let database = try AppDatabase.inMemory(contributors: [SettingsSchema.self])
    let secrets = ScriptedSecretStore()
    let store = try await TestSettings.store(database: database, secrets: secrets)
    let observer = RecordingWriteObserver()
    await store.attachAuditObserver(observer)
    return Harness(database: database, secrets: secrets, store: store, observer: observer)
  }

  /// Proves nothing was announced since `changes` was opened: the follower's next change is
  /// a write made now, alone. The stream coalesces what a follower has not read, so an
  /// announcement of the failed write would surface here as an extra key.
  private func expectNothingAnnounced(
    _ harness: Harness, since changes: AsyncStream<SettingsChange>, recordsBefore: Int
  ) async throws {
    #expect(harness.observer.records.count == recordsBefore)
    try await harness.store.set(Settings.autoCaffeinate, to: true)
    var followed = changes.makeAsyncIterator()
    let next = await followed.next()
    #expect(next?.changedKeys == [Settings.autoCaffeinate.key])
  }

  private func rowExists(_ key: String, in database: AppDatabase) async throws -> Bool {
    try await database.read { db in
      try Bool.fetchOne(
        db, sql: "SELECT EXISTS(SELECT 1 FROM setting WHERE key = ?)", arguments: [key])
        ?? false
    }
  }

  // MARK: - The Keychain half refuses

  /// The previous value could not be read, so there is nothing to roll back TO. Going ahead
  /// would leave a rollback that deletes the existing secret instead of restoring it.
  @Test("A Keychain that will not say what it holds refuses the write and keeps the secret")
  func unreadablePreviousValueKeepsTheSecret() async throws {
    let h = try await harness()
    try await h.store.set(Settings.password, to: originalPassword)
    let recordsBefore = h.observer.records.count
    let changes = await h.store.changes()
    h.secrets.refuse("get", of: Settings.password.key)

    await #expect(throws: ScriptedSecretStore.Refused(operation: "get", key: Settings.password.key))
    {
      try await h.store.write { batch in
        try batch.set(Settings.socketPort, to: 4321)
        try batch.set(Settings.password, to: replacementPassword)
      }
    }

    #expect(h.secrets.peek(Settings.password.key) == originalPassword)
    #expect(await h.store.get(Settings.socketPort) == 1234)
    #expect(try await !rowExists(Settings.socketPort.key, in: h.database))
    try await expectNothingAnnounced(h, since: changes, recordsBefore: recordsBefore)
  }

  /// The first secret had no previous value, so putting it back means DELETING it. Leaving
  /// it would be a credential in the Keychain that no row names.
  @Test("A refused second secret takes a newly staged first one back out")
  func refusedSecondSecretRemovesANewFirstOne() async throws {
    let h = try await harness()
    let changes = await h.store.changes()
    h.secrets.refuse("set", of: Settings.password.key)

    await #expect(throws: ScriptedSecretStore.Refused(operation: "set", key: Settings.password.key))
    {
      try await h.store.write { batch in
        try batch.set(Settings.ntfyToken, to: "token")
        try batch.set(Settings.password, to: replacementPassword)
      }
    }

    #expect(h.secrets.peek(Settings.ntfyToken.key) == nil)
    #expect(h.secrets.peek(Settings.password.key) == nil)
    #expect(try await !rowExists(Settings.ntfyToken.key, in: h.database))
    try await expectNothingAnnounced(h, since: changes, recordsBefore: 0)
  }

  /// The undo is best effort: a Keychain that has just refused a write may refuse the undo
  /// too, and the caller has to hear about the write that failed, not about the undo.
  @Test("A refused undo does not replace the error the caller is told")
  func refusedUndoKeepsTheOriginalError() async throws {
    let h = try await harness()
    try await h.store.set(Settings.password, to: originalPassword)
    let recordsBefore = h.observer.records.count
    h.secrets.lockAfterFirstRefusal()
    h.secrets.refuse("set", of: Settings.ntfyToken.key)

    await #expect(
      throws: ScriptedSecretStore.Refused(operation: "set", key: Settings.ntfyToken.key)
    ) {
      try await h.store.write { batch in
        try batch.set(Settings.password, to: replacementPassword)
        try batch.set(Settings.ntfyToken, to: "token")
      }
    }

    #expect(try await !rowExists(Settings.ntfyToken.key, in: h.database))
    #expect(h.observer.records.count == recordsBefore)
  }

  // MARK: - The SQLite half refuses

  /// The Keychain is written first because it is the store that cannot join the
  /// transaction; when the transaction then fails, every secret it staged is put back, and
  /// the in-memory view never moves.
  @Test("A refused transaction restores every staged secret and moves nothing")
  func refusedTransactionRestoresTheKeychain() async throws {
    let h = try await harness()
    try await h.store.set(Settings.password, to: originalPassword)
    try await h.store.set(Settings.socketPort, to: 2345)
    let recordsBefore = h.observer.records.count
    try await h.database.write { db in try db.execute(sql: "DROP TABLE setting") }

    await #expect(throws: (any Error).self) {
      try await h.store.write { batch in
        try batch.set(Settings.socketPort, to: 4321)
        try batch.set(Settings.password, to: replacementPassword)
        try batch.set(Settings.ntfyToken, to: "token")
      }
    }

    #expect(h.secrets.peek(Settings.password.key) == originalPassword)
    #expect(h.secrets.peek(Settings.ntfyToken.key) == nil)
    #expect(await h.store.get(Settings.socketPort) == 2345)
    #expect(await h.store.secret(Settings.password)?.unsafeStringValue() == originalPassword)
    #expect(h.observer.records.count == recordsBefore)
  }

  // MARK: - Removal

  /// The Keychain goes first and the database row after it (matching `SecretSettings.commit`),
  /// so a refused Keychain delete leaves the database row and in-memory view intact for a
  /// retry rather than orphaning a credential with no row naming it.
  @Test("A removal whose Keychain delete is refused throws, keeps the row, and announces nothing")
  func refusedKeychainDeleteOnRemoval() async throws {
    let h = try await harness()
    try await h.store.set("old", forKey: dynamicKey, isSecret: true)
    let recordsBefore = h.observer.records.count
    let changes = await h.store.changes()
    h.secrets.refuse("delete", of: dynamicKey)

    await #expect(throws: ScriptedSecretStore.Refused(operation: "delete", key: dynamicKey)) {
      try await h.store.remove(forKey: dynamicKey)
    }

    #expect(try await rowExists(dynamicKey, in: h.database))
    #expect(h.secrets.peek(dynamicKey) == "old")
    #expect(await h.store.string(forKey: dynamicKey) == "old")
    try await expectNothingAnnounced(h, since: changes, recordsBefore: recordsBefore)
  }

  // MARK: - What a write that succeeds records

  @Test("An audit record carries a value's JSON and never a secret's")
  func auditRecordShape() async throws {
    let h = try await harness()
    try await h.store.set(Settings.socketPort, to: 2345)
    try await h.store.write { batch in
      try batch.set(Settings.socketPort, to: 4321)
      try batch.set(Settings.password, to: originalPassword)
    }

    let record = try #require(h.observer.records.last)
    let port = try #require(record.changes.first { $0.key == Settings.socketPort.key })
    #expect(port.isSecret == false)
    #expect(port.previousJSON == Data("2345".utf8))
    #expect(port.currentJSON == Data("4321".utf8))
    let password = try #require(record.changes.first { $0.key == Settings.password.key })
    #expect(password.isSecret)
    #expect(password.previousJSON == nil)
    #expect(password.currentJSON == nil)
    #expect(record.removedKeys.isEmpty)
  }

  @Test("A write that moves nothing records nothing, and a removal records the key")
  func auditRecordsOnlyWhatMoved() async throws {
    let h = try await harness()
    try await h.store.set(Settings.socketPort, to: 4321)
    try await h.store.set("value", forKey: dynamicKey)
    let recordsBefore = h.observer.records.count

    try await h.store.set(Settings.socketPort, to: 4321)
    #expect(h.observer.records.count == recordsBefore)

    try await h.store.remove(forKey: dynamicKey)
    #expect(h.observer.records.last == SettingsWriteRecord(changes: [], removedKeys: [dynamicKey]))
  }

  // MARK: - Overrides are never written

  /// A `--set` value wins for this process and is gone with it. A write made under one lands
  /// in the store, where the next run without the override finds it.
  @Test("A command-line override is never persisted, and a write under it is")
  func overrideIsNeverPersisted() async throws {
    let database = try AppDatabase.inMemory(contributors: [SettingsSchema.self])
    let overridden = try await TestSettings.store(
      database: database, commandLineValues: [Settings.socketPort.key: "5555"])
    #expect(await overridden.get(Settings.socketPort) == 5555)
    #expect(try await !rowExists(Settings.socketPort.key, in: database))

    try await overridden.set(Settings.socketPort, to: 4321)
    #expect(await overridden.get(Settings.socketPort) == 5555)

    let nextRun = try await TestSettings.store(database: database)
    #expect(await nextRun.get(Settings.socketPort) == 4321)
  }
}
