//  WebhookSigningSecretTests
//  Where a webhook's signing secret lives, and what each way of touching one does to it.
//
//  The properties worth pinning are the ones a careless change would break silently:
//
//    - the secret is a Keychain item and the column holds a REFERENCE, never the secret;
//    - a re-registration that does not mention a secret leaves it (the upsert);
//    - every path that stops naming an item removes it: rotate, remove, delete;
//    - no response carries the secret;
//    - an export carries it only in its own sealed section, and a restore re-attaches it.

import BBAppStore
import BBCore
import BBDiagnostics
import BBEvents
import BBExport
import BBInterfaces
import BBPersistence
import BBSerialization
import BBSettings
import BBTestSupport
import Foundation
import GRDB
import Logging
import Testing

@Suite("Webhook signing secrets")
struct WebhookSigningSecretTests {

  private struct Harness {
    let database: AppDatabase
    let settings: SettingsStore
    let secrets: InMemorySecretStore
    let keyring: WebhookSigningKeyring
    let server: AdminInterface
  }

  private func harness() async throws -> Harness {
    let database = try AppDatabase.inMemory(contributors: [
      SettingsSchema.self, InterfacesSchema.self,
    ])
    let settings = try await TestSettings.store(database: database)
    let secrets = InMemorySecretStore()
    let keyring = WebhookSigningKeyring(secrets: secrets)
    let server = AdminInterface(
      database: database, alerts: AlertCenter(), countReads: nil,
      webhookSigningKeys: keyring)
    return Harness(
      database: database, settings: settings, secrets: secrets, keyring: keyring, server: server)
  }

  /// What the `webhook` table holds for one row, read straight from SQL.
  private func storedReference(_ database: AppDatabase, id: Int64) async throws -> String? {
    try await database.read { db in
      try String.fetchOne(
        db, sql: "SELECT signing_secret_ref FROM webhook WHERE id = ?", arguments: [id])
    }
  }

  private func itemCount(_ store: InMemorySecretStore, _ reference: String?) throws -> Int {
    guard let reference else { return 0 }
    return try store.get("webhook_signing_secret.\(reference)") == nil ? 0 : 1
  }

  // MARK: - Storage

  @Test("The secret goes to the Keychain and the column holds only a reference to it")
  func secretIsNeverAColumn() async throws {
    let h = try await harness()
    let hook = try await h.server.createWebhook(
      url: "https://example.com/a", events: ["*"], signingSecret: .set("s3cret-value-for-test"))
    let id = try #require(hook.id)

    let reference = try #require(try await storedReference(h.database, id: id))
    #expect(reference != "s3cret-value-for-test")
    #expect(try h.secrets.get("webhook_signing_secret.\(reference)") == "s3cret-value-for-test")

    // Nowhere in the table, under any column.
    let dump = try await h.database.read { db in
      try Row.fetchAll(db, sql: "SELECT * FROM webhook").map { "\($0)" }.joined()
    }
    #expect(!dump.contains("s3cret-value-for-test"))
  }

  @Test("Delivery targets carry the secret; an unsigned webhook stays unsigned")
  func targetsResolveTheSecret() async throws {
    let h = try await harness()
    _ = try await h.server.createWebhook(
      url: "https://example.com/a", events: ["*"], signingSecret: .set("secret-a"))
    _ = try await h.server.createWebhook(url: "https://example.com/b", events: ["*"])

    let targets = try await WebhookRepository(database: h.database, keyring: h.keyring).targets()
    #expect(targets.map(\.signing) == [.secret("secret-a"), .unsigned])
  }

  /// Fail closed: the row says "signed" and the item is gone.
  @Test("A signed webhook whose item is missing is unavailable, not unsigned")
  func missingItemIsUnavailable() async throws {
    let h = try await harness()
    let hook = try await h.server.createWebhook(
      url: "https://example.com/a", events: ["*"], signingSecret: .set("secret-a"))
    let reference = try #require(hook.signingSecretRef)
    try h.secrets.delete("webhook_signing_secret.\(reference)")

    // A fresh keyring, so the cache does not answer for the Keychain.
    let targets = try await WebhookRepository(
      database: h.database, keyring: WebhookSigningKeyring(secrets: h.secrets)
    ).targets()
    guard case .unavailable = targets.first?.signing else {
      Issue.record("expected unavailable, got \(String(describing: targets.first?.signing))")
      return
    }
  }

  // MARK: - Changes

  @Test("Re-registering without a secret keeps it")
  func upsertWithoutSecretKeepsIt() async throws {
    let h = try await harness()
    let first = try await h.server.createWebhook(
      url: "https://example.com/a", events: ["*"], signingSecret: .set("secret-a"))
    let again = try await h.server.createWebhook(
      url: "https://example.com/a", events: ["new-message"])
    #expect(again.signingSecretRef == first.signingSecretRef)
    #expect(again.hasSigningSecret)
  }

  @Test("Rotating replaces the item and removes the old one")
  func rotateRemovesTheOldItem() async throws {
    let h = try await harness()
    let first = try await h.server.createWebhook(
      url: "https://example.com/a", events: ["*"], signingSecret: .set("secret-a"))
    let id = try #require(first.id)
    let rotated = try await h.server.updateWebhook(
      id: id, url: nil, events: nil, signingSecret: .set("secret-b"))

    #expect(rotated.signingSecretRef != first.signingSecretRef)
    #expect(try itemCount(h.secrets, first.signingSecretRef) == 0)
    #expect(try h.keyring.secret(for: try #require(rotated.signingSecretRef)) == "secret-b")
  }

  @Test("Removing the secret unsigns the webhook and deletes the item")
  func removeDeletesTheItem() async throws {
    let h = try await harness()
    let first = try await h.server.createWebhook(
      url: "https://example.com/a", events: ["*"], signingSecret: .set("secret-a"))
    let removed = try await h.server.updateWebhook(
      id: try #require(first.id), url: nil, events: nil, signingSecret: .remove)
    #expect(!removed.hasSigningSecret)
    #expect(try itemCount(h.secrets, first.signingSecretRef) == 0)
  }

  @Test("Deleting a webhook deletes its secret")
  func deleteRemovesTheItem() async throws {
    let h = try await harness()
    let first = try await h.server.createWebhook(
      url: "https://example.com/a", events: ["*"], signingSecret: .set("secret-a"))
    try await h.server.deleteWebhook(id: try #require(first.id))
    #expect(try itemCount(h.secrets, first.signingSecretRef) == 0)
  }

  @Test("An update the database refuses leaves no new item behind")
  func failedWriteDiscardsTheNewItem() async throws {
    let h = try await harness()
    await #expect(throws: StoreError.self) {
      _ = try await h.server.updateWebhook(
        id: 999, url: nil, events: nil, signingSecret: .set("secret-a"))
    }
    #expect(try h.keyring.secret(for: "anything") == nil)
    let count = try await h.database.read { db in
      try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM webhook") ?? -1
    }
    #expect(count == 0)
  }

  @Test("Without a keyring, asking for a secret is refused rather than stored elsewhere")
  func noKeyringRefuses() async throws {
    let database = try AppDatabase.inMemory(contributors: [
      SettingsSchema.self, InterfacesSchema.self,
    ])
    await #expect(throws: StoreError.self) {
      _ = try await WebhookRepository(database: database).upsert(
        url: "https://example.com/a", events: ["*"], signingSecret: .set("secret-a"))
    }
  }

  // MARK: - The wire

  @Test("Responses say whether a secret is set, and never carry it")
  func jsonNeverCarriesTheSecret() async throws {
    let h = try await harness()
    let hook = try await h.server.createWebhook(
      url: "https://example.com/a", events: ["*"], signingSecret: .set("s3cret-value-for-test"))
    #expect(hook.json["hasSigningSecret"]?.boolValue == true)
    let text = String(decoding: try hook.json.serialize(), as: UTF8.self)
    #expect(!text.contains("s3cret-value-for-test"))
    #expect(!text.contains(try #require(hook.signingSecretRef)))
  }

  @Test("signing_secret: absent leaves, a string sets, null or empty removes, else 400")
  func requestParsing() throws {
    func parse(_ body: [String: JSONValue]) throws -> WebhookSigningSecretChange? {
      try AdminInterface.webhookSigningSecret(v1: RequestValues(.object(body)))
    }
    #expect(try parse([:]) == nil)
    #expect(try parse(["signing_secret": .string("abc")]) == .set("abc"))
    #expect(try parse(["signingSecret": .string("abc")]) == .set("abc"))
    #expect(try parse(["signing_secret": .null]) == .remove)
    #expect(try parse(["signing_secret": .string("")]) == .remove)
    #expect(throws: InterfaceError.self) { try parse(["signing_secret": .int64(1)]) }
  }

  // MARK: - Export

  @Test("An export carries the secret sealed, and a restore re-attaches it")
  func exportRoundTrip() async throws {
    let source = try await harness()
    let password = "a-long-enough-passphrase-42"
    try await source.settings.set(Settings.password, to: password)
    _ = try await source.server.createWebhook(
      url: "https://example.com/a", events: ["*"], signingSecret: .set("s3cret-value-for-test"))

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-webhook-secret-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // No manifests: they say which SERVICE fields an archive carries, and the two webhook
    // sections carry none.
    let logger = Logger(label: "bluebubbles.test.webhook-secrets")
    let report = try await ServerExporter(
      database: source.database, settings: source.settings, services: [],
      webhookSigningKeys: source.keyring, serverVersion: "test", logger: logger
    ).export(sections: [.webhooks, .webhookSigningSecrets], to: root, serverPassword: password)

    // Not in the clear anywhere in the archive.
    let raw = try Data(contentsOf: report.url)
    #expect(raw.range(of: Data("s3cret-value-for-test".utf8)) == nil)

    let target = try await harness()
    try await target.settings.set(Settings.password, to: password)
    let importer = ServerImporter(
      database: target.database, settings: target.settings, services: [],
      webhookSigningKeys: target.keyring, logger: logger)
    let inspection = try await importer.inspect(report.url)
    defer { try? FileManager.default.removeItem(at: inspection.directory) }
    let applied = try await importer.apply(
      inspection, sections: [.webhooks, .webhookSigningSecrets], serverPassword: password)
    #expect(applied.counts[.webhookSigningSecrets] == 1)

    let targets = try await WebhookRepository(
      database: target.database, keyring: target.keyring
    ).targets()
    #expect(targets.map(\.signing) == [.secret("s3cret-value-for-test")])
  }

  @Test("Webhook signing secrets are sealed, sensitive and never exported by default")
  func sectionClassification() {
    #expect(ExportSection.webhookSigningSecrets.isSealed)
    #expect(ExportSection.webhookSigningSecrets.isSensitive)
    #expect(!ExportSection.defaultSelection.contains(.webhookSigningSecrets))
  }

  /// A corrupt later section must roll back every database table and leave existing
  /// Keychain webhook signing secrets untouched.
  @Test("A failed multi-section import preserves existing webhooks and their Keychain secrets")
  func failedMultiSectionImportPreservesExistingWebhookSecrets() async throws {
    let source = try await harness()
    _ = try await source.server.createWebhook(
      url: "https://example.com/replacement", events: ["*"])

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-webhook-atomic-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let logger = Logger(label: "bluebubbles.test.webhook-atomic")
    let report = try await ServerExporter(
      database: source.database, settings: source.settings, services: [],
      webhookSigningKeys: source.keyring, serverVersion: "test", logger: logger
    ).export(sections: [.webhooks, .clientBackups], to: root)

    let target = try await harness()
    _ = try await target.server.createWebhook(
      url: "https://example.com/existing", events: ["*"],
      signingSecret: .set("existing-secret-must-survive"))

    let importer = ServerImporter(
      database: target.database, settings: target.settings, services: [],
      webhookSigningKeys: target.keyring, logger: logger)
    let inspection = try await importer.inspect(report.url)
    defer { try? FileManager.default.removeItem(at: inspection.directory) }

    // Corrupt client backups so the multi-section import fails before/during apply.
    let backupsURL = inspection.directory.appendingPathComponent(
      ExportSection.clientBackups.fileName)
    try Data(#"[{"invalid":true}]"#.utf8).write(to: backupsURL)

    await #expect(throws: (any Error).self) {
      _ = try await importer.apply(inspection, sections: [.webhooks, .clientBackups])
    }

    let targets = try await WebhookRepository(
      database: target.database, keyring: target.keyring
    ).targets()
    #expect(targets.map(\.url) == ["https://example.com/existing"])
    #expect(targets.map(\.signing) == [.secret("existing-secret-must-survive")])
  }
}
