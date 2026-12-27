//  WebhookDeliveryService
//  Registers the webhook sink so subscribed endpoints actually receive events.
//
//  Only the webhook sink. ntfy is `NtfyDeliveryService`: registered here, its configuration
//  would sit in THIS manifest's entitlements and it would stop whenever webhooks were
//  switched off. Event sinks are additive by category, so two services is what the model
//  expects.
//
//  Not a `ConfigurableService`: it watches no settings. What a webhook IS lives in the
//  `webhook` table, not in settings, and the sink reads its targets per event so a
//  registration added through the API is delivered to without any restart at all.

import BBBuiltIns
import BBCore
import BBDiagnostics
import BBEvents
import BBInterfaces
import BBServiceKit
import BBSettings
import Logging

/// Registers the webhook sink so subscribed endpoints actually receive events.
///
/// Its own service rather than part of push, because the two are independent delivery routes
/// and a webhook-only install is a first-class deployment: several users run webhooks and no
/// Firebase at all.
/// What the webhook sink is built from: the registrations and their delivery history, and
/// the bus it delivers from.
///
/// No settings at all: what a webhook IS lives in the `webhook` table, which `webhooks`
/// reaches.
struct WebhookDeliveryServiceHost: Sendable {
  let alerts: AlertCenter
  let codecs: CodecNegotiator
  let events: EventBus
  /// The one directory the container holds, over the tracker the settings page reads.
  let webhooks: WebhookDirectory
  /// `health` reads how many webhooks are registered, and one is added or removed over the
  /// API and on the Webhooks page with no restart, so the table is followed and each change
  /// reported.
  let healthReporter: any HealthChangeReporting
}

extension WebhookDeliveryServiceHost {
  /// The composition root's projection.
  init(_ context: AppContext) {
    self.init(
      alerts: context.alerts, codecs: context.codecs, events: context.events,
      webhooks: context.webhooks, healthReporter: context)
  }
}

actor WebhookDeliveryService: Service {
  static let manifest = BuiltInManifests.webhooks
  /// A failing endpoint is the endpoint's problem, not ours; the sink alerts once a
  /// failure becomes persistent and there is nothing here to restart.
  static let restartPolicy = RestartPolicy.never

  typealias Host = WebhookDeliveryServiceHost

  private let alerts: AlertCenter
  private let codecs: CodecNegotiator
  private let events: EventBus
  private let webhooks: WebhookDirectory
  private let healthReporter: any HealthChangeReporting
  private let tableFollow = OwnedTask()
  private let logger = Logger(label: "bluebubbles.webhooks")

  init(host: Host) {
    self.alerts = host.alerts
    self.codecs = host.codecs
    self.events = host.events
    self.webhooks = host.webhooks
    self.healthReporter = host.healthReporter
  }

  func start() async throws {
    // Targets are read per event rather than captured: a webhook added through the API
    // has to start receiving without a restart, which a snapshot taken here would not.
    // `WebhookDirectory` is a Sendable struct over the repository, so this closure holds
    // nothing that points back at the container.
    let directory = webhooks
    let sink = WebhookSink(
      targets: { await directory.targets() },
      negotiator: codecs,
      // The test button's transport, so a test send and real delivery cannot differ.
      transport: directory.transport,
      alerts: alerts,
      // Shared with the context so delivery history outlives a restart of this
      // service, and so the settings page has something to read.
      deliveries: directory.deliveries
    )
    await events.register(sink)

    let registered = await directory.targets().count
    logger.info("Webhook delivery ready", metadata: ["webhooks": .stringConvertible(registered)])

    // The first element is the current table, which the registry is about to publish
    // anyway; every one after it is a change nothing else would tell the registry about,
    // and also retires deleted webhooks' lanes and tracker state without waiting for a
    // subsequent event.
    tableFollow.run { [healthReporter, logger] in
      do {
        var isFirst = true
        for try await rows in directory.registrations() {
          await sink.reconcileTargets(keeping: Set(rows.compactMap(\.id)))
          if isFirst {
            isFirst = false
            continue
          }
          await healthReporter.serviceHealthDidChange(Self.id)
        }
      } catch {
        // The observation failing is a database problem the page reports; the health is
        // then re-read by the registry's sweep rather than by this.
        logger.debug(
          "Stopped following the webhook table",
          metadata: ["error": .string(String(describing: error))])
      }
    }
  }

  func stop() async {
    await tableFollow.stop()
    await events.unregister(.webhook)
  }

  var health: ServiceHealth {
    get async {
      let configured = await webhooks.targets().count
      guard configured > 0 else { return .inactive(reason: "no webhooks configured") }
      return .running
    }
  }
}
