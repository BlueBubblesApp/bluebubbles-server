//  AdminInterface
//  Server administration: alerts, statistics, webhooks, backups, scheduled messages.
//
//  The part of the surface that is about the server rather than about Messages. It is also
//  the part the SwiftUI app leans on hardest: the settings window is almost entirely made
//  of these calls, and in the reference each one is a hand-written IPC channel.

import BBAppStore
import BBAudit
import BBCore
import BBDiagnostics
import BBEvents
import BBIMessage
import BBPersistence
import BBRouteContract
import BBSerialization
import BBSettings
import Foundation
import GRDB
import Logging

package struct AdminInterface: Sendable {

  private let database: AppDatabase
  private let alerts: AlertCenter
  private let settings: SettingsStore
  private let countReads: CountReads?
  /// Where a webhook change is recorded. Nil in tests; the composition root wires the audit
  /// recorder, which decides for itself whether anything is kept.
  private let audit: (any AuditRecording)?
  /// Where webhook signing secrets live. Nil in a test that never sets one; asking for a
  /// secret then is refused rather than written somewhere else.
  private let webhookSigningKeys: WebhookSigningKeyring?
  private let logger: Logger

  package init(
    database: AppDatabase,
    alerts: AlertCenter,
    settings: SettingsStore,
    countReads: CountReads?,
    audit: (any AuditRecording)? = nil,
    webhookSigningKeys: WebhookSigningKeyring? = nil,
    logger: Logger = Logger(label: "bluebubbles.interface.server")
  ) {
    self.database = database
    self.alerts = alerts
    self.settings = settings
    self.countReads = countReads
    self.audit = audit
    self.webhookSigningKeys = webhookSigningKeys
    self.logger = logger
  }

  // MARK: - Alerts

  /// The most recent alerts, newest first.
  ///
  /// Values, not wire rows. The two HTTP projections below differ: v1 is the Node `alert`
  /// row and nothing else, v2 is everything the alert carries, and which one a caller wants
  /// is the route's decision, not this layer's.
  package func alerts(limit: Int = 10) async -> [UserAlert] {
    await alerts.all(limit: limit)
  }

  /// `GET /api/v1/server/alert`: the Node `alert` row, and nothing else.
  ///
  /// Six keys, an integer `id`, `type` in the reference's three-value vocabulary, `value` as
  /// `"title: body"`, and ISO dates. There is no `?fields=extended` here: extra fields are
  /// new surface, and new surface lives in v2 (`.claude/docs/api.md`).
  ///
  /// Static and public so a test can pin the exact key set without standing up a database, a
  /// settings store and a message repository. The key set IS the contract here, and a test
  /// that cannot reach it cheaply is a test nobody writes.
  package static func serialize(v1 alert: UserAlert) -> JSONValue {
    .object([
      // An INTEGER. The reference's `alert.id` is an autoincrement primary key, and a client
      // doing `parseInt(id)` on a UUID gets NaN.
      "id": .int(alert.sequence),
      "type": .string(alert.legacyType),
      "value": .string(alert.legacyValue),
      "isRead": .bool(alert.readAt != nil),
      // ISO 8601, not epoch milliseconds: this route returns a TypeORM entity whose
      // `Date` columns JSON.stringify into strings. See `WireDate`.
      "created": .string(WireDate.iso(alert.createdAt)),
      "updated": .string(WireDate.iso(alert.lastUpdatedAt)),
    ])
  }

  /// `GET /api/v2/server/alert`: everything the alert actually carries.
  ///
  /// The v1 row throws away most of an alert: `value` flattens a title and a body into one
  /// string, `type` folds five severities into three, and the diagnostics, the remedy
  /// actions and the occurrence count have nowhere to go at all.
  ///
  /// `id` is the SAME integer v1 reports, deliberately. The two versions describe the same
  /// alert, and a client reading v2 and marking read over either endpoint must not have to
  /// translate between identity schemes.
  package static func serialize(_ alert: UserAlert) -> AlertResponse {
    AlertResponse(
      id: alert.sequence,
      // The REAL severity, not the reference's folded three. A client that wants to
      // distinguish an error from a critical can, which v1 cannot express.
      severity: alert.severity.rawValue,
      // Separate, rather than concatenated into one `value` string a client has to
      // split on ": ", which breaks the moment a title contains one.
      title: alert.title,
      body: alert.body,
      source: alert.source.rawValue,
      isRead: alert.readAt != nil,
      created: WireDate.iso(alert.createdAt),
      updated: WireDate.iso(alert.lastUpdatedAt),
      // Repeated raises coalesce, so one row can stand for many occurrences. v1 has
      // nowhere to say that and simply looks like a single event.
      occurrenceCount: alert.occurrenceCount,
      lastOccurredAt: WireDate.iso(alert.lastOccurredAt),
      // The remedy travels with the problem. Stable wire names, not Swift
      // descriptions.
      actions: alert.actions.map(\.wireName),
      readAt: alert.readAt.map(WireDate.iso),
      dedupeKey: alert.dedupeKey?.rawValue,
      // The REDACTED report, never the raw context. Anything sourced from a setting marked
      // `isSecret` renders as bullets, and this route is reachable by any authenticated
      // client, including one on a tunnel.
      diagnostics: alert.diagnostics?.redactedReport())
  }

  /// A webhook as `PUT /api/v2/webhook/:id` sends it: the keys and values of the v1 record
  /// (`Webhook.json`), as a type. `V2RouteResponsePinTests` holds the two to each other.
  package static func serialize(_ webhook: Webhook) -> WebhookResponse {
    WebhookResponse(
      id: webhook.id ?? 0, url: webhook.url,
      events: webhook.eventList,
      created: WireDate.iso(webhook.createdAt), followRedirects: webhook.followRedirects,
      hasSigningSecret: webhook.hasSigningSecret)
  }

  /// Marks the named alerts read.
  ///
  /// An empty list marks NOTHING, deliberately. Treating it as "all" reads as a convenience
  /// and behaves as a trap: any caller whose ids fail to parse would silently clear the
  /// user's entire notification list instead of erroring. Marking everything read is
  /// `AlertCenter.markAllRead`, which the app calls directly and no route reaches.
  package func markAlertsRead(ids: [String]) async {
    guard !ids.isEmpty else { return }
    // Sequence numbers are what clients hold, on both versions. UUIDs are still accepted
    // because an older build emitted them, and a client that cached one should not silently
    // stop being able to mark it read.
    await alerts.markRead(sequences: ids.compactMap(Int.init))
    let uuids = ids.compactMap(UUID.init(uuidString:))
    if !uuids.isEmpty { await alerts.markRead(uuids) }
  }

  // MARK: - Statistics

  /// What the database holds, as four counts.
  /// Four counts, each nil when `only` excluded it.
  ///
  /// Optional rather than zero-defaulted, so "not asked for" and "none" stay distinct: the
  /// reference omits the key entirely in the first case, and a client reading `chats: 0`
  /// where it should have read nothing would show an empty server.
  package struct Totals: Sendable, Equatable {
    package let handles: Int?
    package let messages: Int?
    package let chats: Int?
    package let attachments: Int?

    package init(handles: Int?, messages: Int?, chats: Int?, attachments: Int?) {
      self.handles = handles
      self.messages = messages
      self.chats = chats
      self.attachments = attachments
    }
  }

  /// `GET /api/v1/server/statistics/totals`.
  ///
  /// A key is OMITTED when `only` did not ask for it, which is what the reference does
  /// (`getDatabaseTotals` builds its result object one `if` at a time) — not emitted as
  /// zero, which would be a wrong answer rather than an absent one.
  package static func serialize(_ totals: Totals) -> JSONValue {
    var object: [String: JSONValue] = [:]
    if let handles = totals.handles { object["handles"] = .int(handles) }
    if let messages = totals.messages { object["messages"] = .int(messages) }
    if let chats = totals.chats { object["chats"] = .int(chats) }
    if let attachments = totals.attachments { object["attachments"] = .int(attachments) }
    return .object(object)
  }

  /// What the database holds, as four counts.
  ///
  /// - Parameter only: the reference's `only` filter, already normalized to singular
  ///   lower-case names (`handle`, `message`, `chat`, `attachment`). Nil means all four.
  ///
  ///   Honoring it is not tidiness: each of these is a full table scan, and a client
  ///   asking for the chat count on a 420,000-message database was paying for the message,
  ///   handle and attachment scans as well. The route accepted the parameter and counted
  ///   everything regardless.
  package func counts(only: Set<String>? = nil) async throws -> Totals {
    guard let countReads else {
      throw InterfaceError.unavailable("the iMessage database is not readable")
    }
    func wanted(_ name: String) -> Bool { only?.contains(name) ?? true }
    // Run concurrently. Sequentially this is four full table scans one after another, and
    // on a large database that is the difference between a responsive stats page and a
    // visibly stalled one.
    async let handles = wanted("handle") ? countReads.handleCount() : nil
    async let chats = wanted("chat") ? countReads.chatCount() : nil
    async let all = wanted("message") ? countReads.messageCount() : nil
    async let attachments = wanted("attachment") ? countReads.attachmentCount() : nil

    return Totals(
      handles: try await handles,
      messages: try await all,
      chats: try await chats,
      attachments: try await attachments
    )
  }

  // MARK: - Webhooks
  //
  // Storage, the record type, the `events` encoding and the wire projection (`Webhook.json`)
  // all live in `WebhookRepository`. What stays here is the part that is this layer's job:
  // validating what a client sent.

  private var webhookStore: WebhookRepository {
    WebhookRepository(database: database, keyring: webhookSigningKeys)
  }

  package func webhooks() async throws -> [Webhook] {
    try await webhookStore.all()
  }

  /// The event names a webhook may subscribe to: `EventName.webhookSubscribable` and the
  /// `*` wildcard.
  ///
  /// The same set as the reference's `webhookEventOptions`, value for value;
  /// `WebhookEventCatalogTests` keeps the two the same. A name this server emits that the
  /// reference never offered would be accepted here and refused there, which is the
  /// direction that cannot break a client.
  package static let webhookEvents: Set<String> = Set(
    ["*"] + EventName.webhookSubscribable.map(\.rawValue))

  /// Refuses an event name no webhook can subscribe to.
  ///
  /// Here rather than at the route so that every caller meets it, the app's webhook editor
  /// included: a typo stored as an event matches nothing, and the webhook delivers nothing
  /// for its whole life without saying so. The reference's wording, because a client has
  /// been reading these sentences.
  static func validate(events: [String]) throws {
    for name in events where !webhookEvents.contains(name) {
      throw InterfaceError.invalidRequest(
        "Invalid webhook event: \(name)! Webhook must be one of: "
          + webhookEvents.sorted().joined(separator: ",")
      )
    }
  }

  /// - Parameter followRedirects: nil means "no opinion", which on a NEW webhook resolves to
  ///   `Webhook.defaultFollowRedirects` (off) and on an existing one leaves it alone. The
  ///   distinction is load-bearing here rather than tidy: this upserts on the URL, so a client
  ///   re-registering after a reinstall sends the two fields it has always sent, and reading
  ///   that as "off" would silently disarm an endpoint the operator had turned it on for.
  ///
  /// - Parameter signingSecret: nil leaves an existing webhook's secret alone, for the same
  ///   reason. The secret is never logged or audited; whether one is set is.
  package func createWebhook(
    url: String, events: [String], followRedirects: Bool? = nil,
    signingSecret: WebhookSigningSecretChange? = nil
  ) async throws -> Webhook {
    try Self.validate(events: events)
    try Self.validate(url: url)
    let webhook = try await webhookStore.upsert(
      url: url, events: events, followRedirects: followRedirects, signingSecret: signingSecret
    )
    logWebhook(
      "Webhook created", id: webhook.id, url: url, events: events,
      followRedirects: webhook.followRedirects, signed: webhook.hasSigningSecret
    )
    auditWebhook(.webhookCreated, webhook, "Webhook \(webhook.id ?? 0) was registered.")
    return webhook
  }

  package func updateWebhook(
    id: Int64, url: String?, events: [String]?, followRedirects: Bool? = nil,
    signingSecret: WebhookSigningSecretChange? = nil
  ) async throws -> Webhook {
    if let events { try Self.validate(events: events) }
    if let url { try Self.validate(url: url) }
    let webhook = try await webhookStore.update(
      id: id, url: url, events: events, followRedirects: followRedirects,
      signingSecret: signingSecret
    )
    logWebhook(
      "Webhook updated", id: id, url: webhook.url, events: webhook.subscribedEvents,
      followRedirects: webhook.followRedirects, signed: webhook.hasSigningSecret
    )
    auditWebhook(.webhookUpdated, webhook, "Webhook \(id) was changed.")
    return webhook
  }

  /// The audit record for a webhook that was made or changed. The URL goes through the same
  /// redaction the log line uses: a client registering a webhook routinely puts the server
  /// password in its query, and an audit log leaves this Mac.
  private func auditWebhook(_ kind: AuditEventKind, _ webhook: Webhook, _ summary: String) {
    audit?.record(
      AuditEvent(
        kind: kind,
        subject: .webhook(webhook.id ?? 0),
        summary: summary,
        metadata: [
          "url": .string(Redaction.url(webhook.url)),
          "events": .array(webhook.subscribedEvents.map(JSONValue.string)),
          "follow_redirects": .bool(webhook.followRedirects),
          "signed": .bool(webhook.hasSigningSecret),
        ]
      ))
  }

  /// The URL is redacted: it routinely carries the server password in its query.
  ///
  /// `followRedirects` is logged because it changes where the server will send message
  /// content, and a change to it is the kind of thing an operator needs to be able to find
  /// afterwards.
  private func logWebhook(
    _ what: String, id: Int64?, url: String, events: [String], followRedirects: Bool,
    signed: Bool
  ) {
    logger.info(
      "\(what)",
      metadata: [
        "id": .stringConvertible(id ?? 0),
        "url": .string(Redaction.url(url)),
        "events": .string(events.joined(separator: ",")),
        "followRedirects": .stringConvertible(followRedirects),
        "signed": .stringConvertible(signed),
      ])
  }

  package func deleteWebhook(id: Int64) async throws {
    try await webhookStore.delete(id: id)
    logger.info("Webhook deleted", metadata: ["id": .stringConvertible(id)])
    audit?.record(
      AuditEvent(
        kind: .webhookDeleted, subject: .webhook(id), summary: "Webhook \(id) was removed."))
  }

  private static func validate(url: String) throws {
    guard let parsed = URL(string: url), parsed.scheme == "http" || parsed.scheme == "https" else {
      throw InterfaceError.invalidRequest("`url` must be an http or https URL")
    }
  }

  // MARK: - Backups
  //
  // Storage and the record type live in `BackupRepository`. What stays here is validation
  // and the wire projection.

  private var backupStore: BackupRepository { BackupRepository(database: database) }

  package enum BackupKind: String, Sendable {
    case theme
    case settings
  }

  package func backups(kind: BackupKind) async throws -> [Backup] {
    try await backupStore.all(kind: kind.rawValue)
  }

  /// One backup by its exact name, or nil when there is none.
  package func backup(kind: BackupKind, named name: String) async throws -> Backup? {
    try await backups(kind: kind).first { $0.name == name }
  }

  /// The wire shape of a listing: an array of the stored documents.
  ///
  /// A backup whose bytes are no longer valid JSON is skipped rather than failing the whole
  /// listing: one corrupt theme should not make a client unable to load any of them. An
  /// instance method rather than a static because the skip is worth a log line.
  package func serialize(_ backups: [Backup]) -> JSONValue {
    .array(backups.compactMap(document))
  }

  /// One stored document, as the client saved it; nil when its bytes no longer parse.
  package func document(_ row: Backup) -> JSONValue? {
    guard let value = try? JSONValue.parse(row.payload) else {
      logger.warning(
        "Skipping unreadable backup",
        metadata: [
          "kind": .string(row.kind), "backup": .string(row.name),
        ])
      return nil
    }
    return value
  }

  /// Stores a client's document under `name`.
  ///
  /// - Parameter document: the request's `data`, NOT the whole body. A read hands back
  ///   exactly what is stored, and v1 reads answer with the documents themselves, so a stored
  ///   `{name, data}` came back one level too deep and a client restoring a theme found its
  ///   fields under `data` instead of at the top.
  ///
  /// `name` goes into the document as `Backup.document(_:named:)` says.
  package func saveBackup(kind: BackupKind, name: String, payload document: JSONValue) async throws
  {
    guard !name.isEmpty else { throw InterfaceError.invalidRequest("`name` is required") }
    try await backupStore.save(
      kind: kind.rawValue, name: name,
      payload: try Backup.document(document, named: name).serialize())
  }

  /// Deletes one backup by name. Deleting a name that is not stored succeeds: the v1 route
  /// answers 200 either way, and a client retrying a delete must not be told it failed.
  /// - Parameter name: which backup to delete. NOT optional: the repository treats a nil
  ///   name as "every backup of this kind", which is a reasonable primitive and a terrible
  ///   thing to reach from a route. The only caller is the delete route, and it requires
  ///   the name; see the comment there.
  package func deleteBackup(kind: BackupKind, name: String) async throws {
    try await backupStore.delete(kind: kind.rawValue, name: name)
  }
}
