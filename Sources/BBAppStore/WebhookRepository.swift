//  WebhookRepository
//  The only path to the `webhook` table.
//
//  One decoder for the table: the CRUD the API exposes and the delivery path both read
//  through here. Two decoders would be one place for them to disagree, and the `events`
//  column (a JSON array stored as text) is exactly the sort of column they would disagree
//  about. Parsing `events` happens once, in `subscribedEvents`.

import BBCore
import BBEvents
import BBPersistence
import Foundation
import GRDB

/// A registered webhook endpoint.
package struct Webhook: Sendable, Codable, FetchableRecord, PersistableRecord {
  package static let databaseTableName = "webhook"

  package var id: Int64?
  package var url: String
  /// A JSON array of event names, stored as text. `["*"]` means everything, which is what a
  /// client that sends no list gets.
  package var events: String
  package var createdAt: Date
  /// Whether delivery may follow a 3xx. See `InterfacesSchema`'s migration for why this is
  /// `true` on a row that predates the column and `false` on a new one.
  package var followRedirects: Bool
  /// The Keychain item holding this webhook's signing secret, or nil when it is unsigned.
  /// A reference, never the secret; see `WebhookSigningKeyring`.
  package var signingSecretRef: String? = nil

  enum CodingKeys: String, CodingKey {
    case id, url, events
    case createdAt = "created_at"
    case followRedirects = "follow_redirects"
    case signingSecretRef = "signing_secret_ref"
  }

  /// Whether deliveries to this webhook are signed.
  package var hasSigningSecret: Bool { signingSecretRef != nil }

  /// What a webhook created with no opinion gets. Named rather than written as a literal at
  /// the three call sites that need it (the repository, the interface, the handler), so
  /// "off by default" is one fact.
  package static let defaultFollowRedirects = false

  /// The `events` column decoded, or nil when it cannot be. The one place that column is
  /// interpreted. Nil is DISTINCT from an empty list: the first is a row this server cannot
  /// act on, which the webhooks page names as such, and the second never occurs: `encode`
  /// writes `["*"]` for "no list". `try?` here because nil IS the report.
  package var decodedEvents: [String]? {
    (try? JSONValue.parse(Data(events.utf8)))?.arrayValue?.compactMap(\.stringValue)
  }

  /// What the delivery path subscribes this endpoint to. An undecodable column subscribes
  /// it to nothing rather than to everything: the page says why, and editing the webhook
  /// rewrites the column.
  package var subscribedEvents: [String] { decodedEvents ?? [] }

  /// Event names as the stored JSON array. An empty list means everything, which is what a
  /// client that sends no list gets.
  package static func encode(events: [String]) -> String {
    guard !events.isEmpty else { return "[\"*\"]" }
    let data = (try? JSONValue.array(events.map(JSONValue.string)).serialize()) ?? Data()
    let encoded = String(decoding: data, as: UTF8.self)
    return encoded.isEmpty ? "[\"*\"]" : encoded
  }
}

package struct WebhookRepository: Sendable {

  private let database: AppDatabase
  /// Where signing secrets live. Nil for a caller that never touches one (the exporter's row
  /// read, the legacy migration): asking such a repository to change a secret throws, and its
  /// targets report a signed webhook as `unavailable` rather than posting it unsigned.
  private let keyring: WebhookSigningKeyring?

  package init(database: AppDatabase, keyring: WebhookSigningKeyring? = nil) {
    self.database = database
    self.keyring = keyring
  }

  package func all() async throws -> [Webhook] {
    try await database.read { db in
      try Webhook.order(Column("id")).fetchAll(db)
    }
  }

  /// The table, now and after every change to it.
  ///
  /// Whichever path wrote (this process's API, the settings window, a client over HTTP)
  /// the follower sees the new list, so a page showing it never has to re-read on a timer.
  /// The first element is the current table. Throws only if the database itself fails,
  /// which a follower reports the way a failed `all()` is reported.
  ///
  /// A plain stream rather than GRDB's own sequence type, so a caller follows the table
  /// without importing GRDB: the same reason `read` takes a closure rather than handing
  /// out the queue.
  package func changes() -> AsyncThrowingStream<[Webhook], any Error> {
    database.changes { db in
      try Webhook.order(Column("id")).fetchAll(db)
    }
  }

  /// The delivery path's view: endpoints with their subscriptions already decoded.
  package func targets() async throws -> [WebhookTarget] {
    // Decoded records, not GRDB `Row`s, cross the boundary: a `Row` borrows the statement's
    // storage and is not Sendable. The Keychain is read OUTSIDE the closure, so a slow
    // `securityd` never holds the database's reader.
    let rows = try await database.read { db in
      try Webhook.order(Column("id")).fetchAll(db)
    }
    return rows.map {
      WebhookTarget(
        id: $0.id ?? 0, url: $0.url, events: $0.subscribedEvents,
        followRedirects: $0.followRedirects, signing: signing(for: $0.signingSecretRef)
      )
    }
  }

  private func signing(for reference: String?) -> WebhookSigning {
    guard let reference else { return .unsigned }
    guard let keyring else { return .unavailable("Signing secrets are not available here") }
    return keyring.signing(for: reference)
  }

  /// Every signing secret a registered webhook references, by reference, for a sealed export.
  /// A reference whose item cannot be read is left out; the restored webhook then reports it.
  package func signingSecrets() async throws -> [String: String] {
    guard let keyring else { return [:] }
    let references = try await database.read { db in
      try Webhook.order(Column("id")).fetchAll(db).compactMap(\.signingSecretRef)
    }
    var secrets: [String: String] = [:]
    for reference in references {
      if let secret = try? keyring.secret(for: reference) { secrets[reference] = secret }
    }
    return secrets
  }

  /// Writes the secret a change asks for, BEFORE the row that will name it.
  ///
  /// That order means a row never references an item that does not exist yet. The opposite
  /// failure, an item no row references, is what `settle` cleans up and is harmless if it
  /// cannot: an orphaned item signs nothing.
  private func prepare(_ change: WebhookSigningSecretChange?) throws -> String? {
    guard case .set(let secret) = change else { return nil }
    guard let keyring else {
      throw StoreError.invalidRequest("signing secrets cannot be changed here")
    }
    guard !secret.isEmpty else {
      throw StoreError.invalidRequest("a signing secret cannot be empty")
    }
    return try keyring.store(secret)
  }

  /// The reference the row should hold after `change`.
  private static func reference(
    after change: WebhookSigningSecretChange?, current: String?, prepared: String?
  ) -> String? {
    switch change {
    case nil: current
    case .set: prepared
    case .remove: nil
    }
  }

  /// Removes the item a row stopped naming. Best effort; see `prepare`.
  private func discard(_ reference: String?) {
    guard let reference else { return }
    try? keyring?.remove(reference)
  }

  /// Registers an endpoint, or updates the one already on that URL.
  ///
  /// Upserted on the unique URL rather than inserted: registering the same webhook twice is
  /// what a client does after a reinstall, and a constraint failure there reads as "the
  /// server is broken" rather than "you already have this".
  ///
  /// `followRedirects` nil means "leave whatever is there", which matters because this
  /// upserts: a client re-registering a webhook after a reinstall sends the same two fields
  /// it always has, and that must not silently flip an endpoint the operator had turned
  /// redirect-following ON for. A row that does not exist yet takes `defaultFollowRedirects`.
  ///
  /// `signingSecret` nil leaves the secret alone for the same reason: a re-registration that
  /// does not mention one must not unsign an endpoint whose receiver now requires it.
  package func upsert(
    url: String, events: [String], followRedirects: Bool? = nil,
    signingSecret: WebhookSigningSecretChange? = nil
  ) async throws -> Webhook {
    let encoded = Webhook.encode(events: events)
    let prepared = try prepare(signingSecret)
    do {
      let (record, previous) = try await database.write { db in
        let existing = try Webhook.filter(Column("url") == url).fetchOne(db)
        var record = Webhook(
          id: existing?.id,
          url: url,
          events: encoded,
          createdAt: Date(),
          followRedirects: followRedirects
            ?? existing?.followRedirects
            ?? Webhook.defaultFollowRedirects,
          signingSecretRef: Self.reference(
            after: signingSecret, current: existing?.signingSecretRef, prepared: prepared)
        )
        try record.save(db)
        if record.id == nil { record.id = db.lastInsertedRowID }
        return (record, existing?.signingSecretRef)
      }
      if previous != record.signingSecretRef { discard(previous) }
      return record
    } catch {
      discard(prepared)
      throw error
    }
  }

  /// Changes an endpoint's URL, its subscriptions, or both.
  ///
  /// Separate from `upsert` even though that one upserts, because the upsert is keyed on
  /// the URL: editing an endpoint's address through it would leave the old address
  /// registered and still being called, which is the opposite of what editing it means.
  package func update(
    id: Int64, url: String?, events: [String]?, followRedirects: Bool? = nil,
    signingSecret: WebhookSigningSecretChange? = nil
  ) async throws -> Webhook {
    let encoded = events.map(Webhook.encode(events:))
    let prepared = try prepare(signingSecret)
    do {
      let (record, previous) = try await write(
        id: id, url: url, encoded: encoded, followRedirects: followRedirects,
        signingSecret: signingSecret, prepared: prepared)
      if previous != record.signingSecretRef { discard(previous) }
      return record
    } catch {
      discard(prepared)
      throw error
    }
  }

  private func write(
    id: Int64, url: String?, encoded: String?, followRedirects: Bool?,
    signingSecret: WebhookSigningSecretChange?, prepared: String?
  ) async throws -> (Webhook, previous: String?) {
    try await database.write { db in
      guard var record = try Webhook.filter(Column("id") == id).fetchOne(db) else {
        throw StoreError.notFound(.webhook)
      }
      let previous = record.signingSecretRef
      if let url {
        // The URL column is unique, so moving one endpoint onto another's address would
        // fail at the constraint with nothing explaining which of the two rows was the
        // problem.
        let existing = try Webhook.filter(Column("url") == url).fetchOne(db)
        if let existing, existing.id != id {
          throw StoreError.invalidRequest(
            "another webhook is already registered for that URL")
        }
        record.url = url
      }
      if let encoded { record.events = encoded }
      if let followRedirects { record.followRedirects = followRedirects }
      record.signingSecretRef = Self.reference(
        after: signingSecret, current: previous, prepared: prepared)
      try record.update(db)
      return (record, previous)
    }
  }

  /// Deletes the row, then the Keychain item it named.
  package func delete(id: Int64) async throws {
    let reference: String?? = try await database.write { db in
      guard let record = try Webhook.filter(Column("id") == id).fetchOne(db) else { return nil }
      try record.delete(db)
      return .some(record.signingSecretRef)
    }
    guard let reference else { throw StoreError.notFound(.webhook) }
    discard(reference)
  }
}
