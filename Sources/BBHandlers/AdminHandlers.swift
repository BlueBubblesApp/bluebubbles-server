//  AdminHandlers
//  Controllers for server administration.
//
//  Alerts, statistics, webhooks, backups, and the restart routes. All `server:admin` scope
//  except the statistics and alert reads, which keep the v1 scoping: the brute-force
//  target is `statistics/totals`, and failure-only rate limiting is what covers it rather
//  than a scope change that would break clients. See `docs/AUTH.md` § "2. Access control".

import BBCore
import BBEvents
import BBHTTPAPI
import BBInterfaces
import BBRouteContract
import BBSerialization
import Foundation

package enum AdminHandlers {

  package static func register(
    into registry: inout HandlerRegistry,
    context: some AlertProviding & LoggerProviding & ServerControlling
      & AdminInterfaceProviding & SettingsProviding
  ) {
    registerAlerts(into: &registry, context: context)
    registerStatistics(into: &registry, context: context)
    registerWebhooks(into: &registry, context: context)
    registerBackups(into: &registry, context: context)
    registerLifecycle(into: &registry, context: context)
  }

  // MARK: - Alerts

  private static func registerAlerts(
    into registry: inout HandlerRegistry,
    context: some AlertProviding & LoggerProviding & ServerControlling
      & AdminInterfaceProviding & SettingsProviding
  ) {
    registry.register(.serverAlerts) { request in
      let server = context.admin
      // The reference ignores `limit` entirely and answers with 10 alerts. Honoring the
      // parameter is additive and allowed; the DEFAULT has to match,
      // or a client that pages by counting rows sees a different world.
      return .data(
        .array(
          await server.alerts(limit: try request.read(ServerAlertsInput.limit) ?? 10).map(
            AdminInterface.serialize(v1:)))
      )
    }

    // v2: everything an alert carries. A higher default limit than v1's ten, because this
    // is the shape something browsing a history would read rather than the one a client
    // polls for the newest few.
    registry.register(.serverAlertsV2) { request in
      let server = context.admin
      return .encodedList(
        await server.alerts(limit: try request.read(ServerAlertsV2Input.limit) ?? 100).map(
          AdminInterface.serialize))
    }

    registry.register(.serverMarkAlertRead) { request in
      let server = context.admin
      let values = try request.values()

      // Numbers or strings, and never empty; see `AdminInterface.alertIdentifiers(ids:id:)`.
      let ids = try AdminInterface.requireAlertIdentifiers(
        ids: try values.read(ServerMarkAlertReadInput.ids),
        id: try values.read(ServerMarkAlertReadInput.id))

      await server.markAlertsRead(ids: ids)
      return .data(nil)
    }

    // Same ids, same rules. Duplicated rather than shared so a v2 client never has to
    // drop back to a v1 path to finish a flow it started on v2.
    registry.register(.serverMarkAlertReadV2) { request in
      let server = context.admin
      let values = try request.values()
      let ids = try AdminInterface.requireAlertIdentifiers(
        ids: try values.read(ServerMarkAlertReadV2Input.ids),
        id: try values.read(ServerMarkAlertReadV2Input.id))
      await server.markAlertsRead(ids: ids)
      return .data(nil)
    }
  }

  // MARK: - Statistics

  private static func registerStatistics(
    into registry: inout HandlerRegistry,
    context: some AlertProviding & LoggerProviding & ServerControlling
      & AdminInterfaceProviding & SettingsProviding
  ) {
    // `only` here as well as on the two media-statistics routes, which had it and this did
    // not. Each of these totals is a full table scan, so a client asking for one was paying
    // for four; the parameter was accepted and dropped.
    registry.register(.serverStatTotals) { request in
      let server = context.admin
      let wanted = MediaHandlers.requestedCategories(
        try request.read(ServerStatTotalsInput.only))
      return .data(AdminInterface.serialize(try await server.counts(only: wanted)))
    }
  }

  // MARK: - Webhooks

  private static func registerWebhooks(
    into registry: inout HandlerRegistry,
    context: some AlertProviding & LoggerProviding & ServerControlling
      & AdminInterfaceProviding & SettingsProviding
  ) {
    // `?id=` and `?url=` filter, as the reference's `getWebhooks({ url, id })` does. Both
    // were accepted and ignored, so a client asking about one webhook got all of them.
    registry.register(.webhookList) { request in
      let server = context.admin
      var webhooks = try await server.webhooks()
      if let id = try request.read(WebhookListInput.id).map(Int64.init) {
        webhooks = webhooks.filter { $0.id == id }
      }
      if let url = try request.read(WebhookListInput.url), !url.isEmpty {
        webhooks = webhooks.filter { $0.url == url }
      }
      return .data(.array(webhooks.map(\.json)))
    }

    registry.register(.webhookCreate) { request in
      let server = context.admin
      let values = try request.values()
      let url = try values.require(WebhookCreateInput.url)
      let events =
        try AdminInterface.webhookEventNames(v1: try values.read(WebhookCreateInput.events))
        ?? ["*"]
      return .data(
        try await server.createWebhook(
          url: url, events: events,
          followRedirects: try values.read(WebhookCreateInput.followRedirects),
          signingSecret: try AdminInterface.webhookSigningSecret(
            sent: try values.read(WebhookCreateInput.signing_secret))
        ).json)
    }

    registry.register(.webhookUpdate) { request in
      let server = context.admin
      let id = try request.identifier()
      let values = try request.values()
      // Absent means "leave it alone", which is not the same as an empty list: a body
      // carrying only `events` must not blank out the URL.
      let url = try values.read(WebhookUpdateInput.url)
      let events = try AdminInterface.webhookEventNames(
        v1: try values.read(WebhookUpdateInput.events))
      return .encoded(
        AdminInterface.serialize(
          try await server.updateWebhook(
            id: id, url: url, events: events,
            followRedirects: try values.read(WebhookUpdateInput.followRedirects),
            signingSecret: try AdminInterface.webhookSigningSecret(
              sent: try values.read(WebhookUpdateInput.signing_secret)))))
    }

    registry.register(.webhookDelete) { request in
      let server = context.admin
      let id = try request.identifier()
      try await server.deleteWebhook(id: id)
      return .data(nil)
    }
  }

  // MARK: - Backups

  /// Internal rather than private so a test can mount these six routes alone.
  static func registerBackups(
    into registry: inout HandlerRegistry, context: some AdminInterfaceProviding
  ) {
    for (kind, prefix, notFound, nameField):
      (AdminInterface.BackupKind, HandlerID, String, InputField<String>) in [
        (.theme, .backupGetTheme, "No theme found!", BackupGetThemeInput.name),
        (.settings, .backupGetSettings, "No settings found!", BackupGetSettingsInput.name),
      ]
    {
      // Without `?name=`, every document as an array. With it, that ONE document as the
      // `data` object, not an array of one, and no `data` key at all when nothing has that
      // name. A client asking for one theme reads `data` as the theme.
      registry.register(prefix) { request in
        let server = context.admin
        guard let name = try request.read(nameField), !name.isEmpty else {
          return .data(server.serialize(try await server.backups(kind: kind)))
        }
        guard let row = try await server.backup(kind: kind, named: name),
          let document = server.document(row)
        else {
          return .data(nil, message: notFound)
        }
        return .data(document)
      }
    }

    for (kind, id, nameField, dataField):
      (AdminInterface.BackupKind, HandlerID, InputField<String>, InputField<JSONValue>) in [
        (.theme, .backupCreateTheme, BackupCreateThemeInput.name, BackupCreateThemeInput.data),
        (
          .settings, .backupCreateSettings, BackupCreateSettingsInput.name,
          BackupCreateSettingsInput.data
        ),
      ]
    {
      registry.register(id) { request in
        let server = context.admin
        let values = try request.values()
        let name = try values.require(nameField)
        // `data` is what is stored and what a read returns, NOT the whole body: the body is
        // `{name, data}`, and a read answers with the document the client saved. The
        // validator has already required `data`.
        guard let document = try values.read(dataField) else {
          throw BadRequest(RequestValues.missing("data"))
        }
        try await server.saveBackup(kind: kind, name: name, payload: document)
        // Nothing is RETURNED, though. The reference answers a save with
        // `{status, message}` and no `data` key; see
        // Fixtures/http/post_api_v1_backup_theme-5baa61-200.json, and an added key
        // fails the compatibility diff exactly like a missing one.
        return .data(nil)
      }
    }

    for (kind, id, nameField): (AdminInterface.BackupKind, HandlerID, InputField<String>) in [
      (.theme, .backupDeleteTheme, BackupDeleteThemeInput.name),
      (.settings, .backupDeleteSettings, BackupDeleteSettingsInput.name),
    ] {
      registry.register(id) { request in
        let server = context.admin
        // REQUIRED, and this is a data-loss fix rather than tidiness. The name was
        // optional here and `BackupRepository.delete` skips its filter when the name is
        // nil, so `DELETE /backup/theme` with no name deleted EVERY theme the user had.
        // The v1 validator requires it IN THE BODY (`required|string|min:3|max:50`), so a
        // request reaching this line has one there; the `require` is the backstop that
        // keeps a nameless delete impossible if the rule set ever changes. A name in the
        // query string alone is refused by that validator first, which is why this route
        // does not read one.
        let name = try request.values().require(nameField)
        try await server.deleteBackup(kind: kind, name: name)
        return .data(nil)
      }
    }
  }

  // MARK: - Lifecycle

  private static func registerLifecycle(
    into registry: inout HandlerRegistry,
    context: some AlertProviding & LoggerProviding & ServerControlling
      & AdminInterfaceProviding & SettingsProviding
  ) {
    // Both restarts are GET, which is not what we would choose for a non-idempotent
    // action, but clients issue them that way and the route table is frozen.
    // Answered before restarting, not after: see `ServerControlling.scheduleRestart`. The
    // restart runs on the lifecycle's task, not on one this handler would leave unowned.
    registry.register(.serverRestartServices) { _ in
      await context.scheduleRestart(.services, after: .zero)
      // No `data`. The reference sends the message and nothing else, and the two-way diff
      // counts an added field as a break in the same way as a dropped one.
      return .data(nil)
    }

    // The hard restart replaces the PROCESS rather than cycling the services. A beat first,
    // so this response is on the wire before the listener goes away; without it the client
    // reliably sees a dropped connection and reports a restart that in fact worked.
    registry.register(.serverRestartAll) { _ in
      await context.scheduleRestart(.process, after: .milliseconds(500))
      return .data(nil)
    }
  }
}

// MARK: - Capabilities

extension AdminHandlers {

  /// `GET /api/v2/server/capabilities`.
  ///
  /// What a client may offer here, by feature. Thin by design: `CapabilityReport` assesses
  /// and projects, and the container gathers what it is assessed against.
  package static func registerCapabilities(
    into registry: inout HandlerRegistry,
    context: some CapabilityReportProviding
  ) {
    registry.register(.serverCapabilities) { _ in
      .encoded(CapabilityReport.serialize(await context.capabilityReport()))
    }
  }
}

// MARK: - Subscription

extension AdminHandlers {

  /// `GET /api/v2/server/subscription`.
  ///
  /// The counterpart to a 402: what this server is entitled to, so a client can explain or
  /// hide a paid feature rather than offering it and then being refused. Deliberately
  /// answerable on an unlicensed server — the unlicensed answer is the useful one.
  ///
  /// Thin by design. `SubscriptionReport` owns the projection, `LicenseStatus` owns the
  /// vocabulary, and nothing here decides anything.
  package static func registerSubscription(
    into registry: inout HandlerRegistry,
    context: some LicenseStatusProviding
  ) {
    registry.register(.serverSubscription) { _ in
      .encoded(
        SubscriptionReport.serialize(SubscriptionReport(status: await context.licenseStatus())))
    }
  }
}
