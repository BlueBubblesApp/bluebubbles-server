//  WebhooksModel
//  Delivery outcomes and the registered list, followed for the life of the server.
//
//  The API & Webhooks page re-read everything on a ten-second sleep, the one timer the app
//  had, because the tracker had nothing to follow and the table could be written by a
//  client over HTTP with nothing in this process hearing about it. Both stream: the tracker
//  yields its table on every recorded outcome, and GRDB re-runs the registration read after
//  every commit to the table, whichever path wrote it.
//
//  The two halves are held differently on purpose. The outcomes ARE the state, so they are
//  held here. The registrations are only counted: the page reads the rows itself through its
//  own `ScreenModel`, so a read that fails lands where the page can say so, and this model
//  hands it a version to key that read on.
//
//  It is also the app's one door for CHANGING a webhook: `register`, `update` and `remove`
//  each run as the operator, so the editor sheet and the list cannot
//  forget to say who made the change. `OperatorAttributionPolicyTests` checks every one.

import BBAppStore
import BBCore
import BBEvents
import BBInterfaces
import Foundation
import Observation

@Observable
@MainActor
package final class WebhooksModel {

  /// What each webhook's last delivery did, by webhook id. Empty when there is no server.
  package private(set) var deliveries: [Int64: WebhookDeliveryState] = [:]

  package init() {}
  /// Bumped on every change to the webhook table, so the page's own read can be keyed on
  /// it. A counter rather than the rows: the read is the page's, and it throws. `detach`
  /// leaves it where it is: it only ever moves forward.
  package private(set) var registrationsVersion = 0

  private let deliveryStream = OwnedTask()
  private let registrationStream = OwnedTask()

  /// Where a webhook is registered, changed and removed. Nil with no server, which every
  /// write answers with `ServerNotRunning`.
  @ObservationIgnored private var admin: AdminInterface?

  /// Follows both streams.
  ///
  /// The outcomes are subscribed BEFORE their seed read, so an outcome recorded between the
  /// two is not lost. The registrations need no seed: a GRDB observation's first element is
  /// the current table, so the counter moves once as soon as it attaches.
  package func attach(_ directory: WebhookDirectory, admin: AdminInterface) {
    self.admin = admin
    let tracker = directory.deliveries
    deliveryStream.run { @MainActor [weak self] in
      let changes = await tracker.changes()
      guard let model = self else { return }
      model.deliveries = await tracker.all()
      for await table in changes {
        guard let model = self else { return }
        model.deliveries = table
      }
    }
    registrationStream.run { @MainActor [weak self] in
      await TableChangeCounter.count(
        named: "webhookRegistrations", of: { directory.registrations() }
      ) {
        guard let model = self else { return false }
        model.registrationsVersion += 1
        return true
      }
    }
  }

  /// Stops both follows and clears the outcomes, so a stopped server shows none.
  ///
  /// Waits for each follow to return before clearing: a follow canceled while suspended in
  /// its seed resumes and writes, and that write has to land before the clear, not after.
  package func detach() async {
    await deliveryStream.stop()
    await registrationStream.stop()
    admin = nil
    deliveries = [:]
  }

  // MARK: - Changes, as the operator

  /// Registers an endpoint. `followRedirects` and `signingSecret` are passed, never left to
  /// default: the interface reads nil as "no opinion" so a client that has never heard of a
  /// switch cannot disarm it by omission, and the app always has an opinion.
  @discardableResult
  package func register(
    url: String, events: [String], followRedirects: Bool,
    signingSecret: WebhookSigningSecretChange?
  ) async throws -> Webhook {
    let admin = try admin.orServerNotRunning()
    return try await asOperator {
      try await admin.createWebhook(
        url: url, events: events, followRedirects: followRedirects,
        signingSecret: signingSecret)
    }
  }

  @discardableResult
  package func update(
    id: Int64, url: String, events: [String], followRedirects: Bool,
    signingSecret: WebhookSigningSecretChange?
  ) async throws -> Webhook {
    let admin = try admin.orServerNotRunning()
    return try await asOperator {
      try await admin.updateWebhook(
        id: id, url: url, events: events, followRedirects: followRedirects,
        signingSecret: signingSecret)
    }
  }

  package func remove(id: Int64) async throws {
    let admin = try admin.orServerNotRunning()
    try await asOperator { try await admin.deleteWebhook(id: id) }
  }
}
