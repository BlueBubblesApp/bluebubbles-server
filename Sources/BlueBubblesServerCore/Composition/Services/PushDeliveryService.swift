//  PushDeliveryService
//  Firebase Cloud Messaging as a registry service. Optional: declines when unconfigured.

import BBBuiltIns
import BBDiagnostics
import BBEvents
import BBHTTPClient
import BBInterfaces
import BBMetrics
import BBPushKit
import BBServiceKit
import BBSettings

/// What the push stack is built from.
///
/// Wide, and the width is the point rather than an accident: this one service constructs the
/// whole push stack, gates on the credential store, joins the notification lane, and
/// publishes a runtime. Every member is used, and the list is the evidence that those are four
/// jobs rather than one. Splitting it is a separate change; naming what it reaches is what
/// makes the case for it.
struct PushDeliveryServiceHost: Sendable {
  /// Asked for this service's own scope.
  let scopes: any ScopedSettingsProviding
  /// The Firebase credentials and no other Keychain item, over the SHARED store, not a fresh
  /// in-memory one. With its own store this would find no credentials, decline to run, and
  /// report "push is not configured" on a machine where it demonstrably is.
  let pushCredentials: PushCredentialStore
  let alerts: AlertCenter
  let codecs: CodecNegotiator
  let events: EventBus
  let notifications: NotificationSink
  let deviceDirectory: DeviceDirectory
  /// A restart the Firebase restart document asks for; see `ServerControlling`.
  let scheduleRestart: @Sendable (ServerRestart, Duration) async -> Void
  let publisher: any RuntimePublishing
  /// Where each delivery report is counted for the dashboard.
  let metrics: ServerMetrics
  let http: any HTTPTransport
}

extension PushDeliveryServiceHost {
  /// The composition root's projection.
  init(_ context: AppContext) {
    self.init(
      scopes: context, pushCredentials: context.pushCredentials, alerts: context.alerts,
      codecs: context.codecs, events: context.events, notifications: context.notifications,
      deviceDirectory: context.deviceDirectory,
      scheduleRestart: { kind, delay in await context.scheduleRestart(kind, after: delay) },
      publisher: context, metrics: context.metrics, http: context.http)
  }
}

actor PushDeliveryService: Service, GatedService, ConfigurableService {
  static let manifest = BuiltInManifests.push

  typealias Host = PushDeliveryServiceHost

  /// Every setting this service touches, checked against what its manifest declares.
  private let scoped: ScopedSettings
  private let events: EventBus
  private let notifications: NotificationSink
  private let codecs: CodecNegotiator
  /// A `Sendable` struct over the device table, so the sink's token closure holds nothing
  /// that points back at the container.
  private let deviceDirectory: DeviceDirectory
  private let credentials: PushCredentialStore
  /// Where `push` is handed to the container, and taken back on stop.
  private let published: PublishedSlot<PushService>
  /// Reachable so `PushInterface` can drive setup (importing credentials, provisioning a
  /// project, sending a test notification) against the SAME service the sink delivers
  /// through, rather than a second one that would have its own token cache and its own idea
  /// of whether push is configured.
  let push: PushService
  /// Why the last `start` left push off, read by `health`.
  ///
  /// `PushService.start` does not throw when it falls back (a Keychain refusal, credentials
  /// that no longer parse, a project Google says is gone), so the registry records a clean
  /// start. Without this the row read "running" on a server that would never send a
  /// notification. Captured here rather than awaited in `health`, because it moves only
  /// inside `start`, which is a transition the registry performs and publishes.
  private var unavailability: PushUnavailability?

  init(host: Host) {
    let app = host
    let scopedForURL = app.scopes.scopedSettings(for: Self.manifest)
    self.scoped = scopedForURL
    self.events = app.events
    self.notifications = app.notifications
    self.codecs = app.codecs
    self.deviceDirectory = app.deviceDirectory
    let credentials = app.pushCredentials
    self.credentials = credentials
    self.published = PublishedSlot(.pushDelivery, in: app.publisher)
    self.push = PushService(
      credentials: credentials,
      http: app.http,
      // Push's own notices: credentials moved to the Keychain, a project Google says is
      // gone, insecure rules repaired. Each is a distinct event, so no dedupe key.
      alerts: AlertCenterReporter(center: app.alerts, source: .push, severity: .warning).raise,
      // Scheduled, never awaited: the watcher calls this from its own poll task, and the
      // restart stops this service, which stops the watcher. Awaited there, the restart
      // canceled the task that was running it, part-way through bringing the server back.
      onRestart: { await app.scheduleRestart(.services, .zero) },
      pruneTokens: { tokens in await app.deviceDirectory.prune(tokens: tokens) },
      persistLastRestart: { timestamp in
        await scopedForURL.trySet(Settings.lastFcmRestart, to: Int(timestamp))
      },
      serverURL: { await scopedForURL.valueOrDefault(Settings.serverAddress) },
      onReport: { [metrics = app.metrics] report in metrics.notePush(report) }
    )
  }

  /// Push is optional. With no credentials this declines, the server starts clean, and
  /// nothing is logged as a defect.
  ///
  /// It reads the CREDENTIAL STORE, not the service. `push.isConfigured` reports what the
  /// last `start` found, and the gate runs BEFORE `start`, so asking the service would be
  /// asking a question whose answer is always "no" on a server that has not started push
  /// yet, which is every server. `PushWiringTests` pins this.
  func canRun() async -> Bool { await credentials.isConfigurable() }

  /// The manifest's read (`server_address`) plus the remote-restart switch, which has no
  /// presentation (its control is on the Firebase page) and so cannot be declared without
  /// putting a column name on the permissions list.
  static var watchedSettings: Set<String> {
    manifestWatchedSettings.union([Settings.remoteRestartEnabled.key])
  }

  func start() async throws {
    // Read here rather than at construction: the registry builds services synchronously
    // and settings are actor-isolated, so there is no `await` available in `init`.
    await push.configure(
      PushConfiguration(
        remoteRestartEnabled: try await scoped.get(Settings.remoteRestartEnabled),
        lastHonoredRestart: Int64(try await scoped.get(Settings.lastFcmRestart))
      )
    )
    await push.start()
    unavailability = await push.unavailability
    // Handed to the context rather than looked up from it: see `RuntimeKey.pushDelivery`.
    await published.publish(push)

    // Joining the shared notification lane is what makes push actually deliver. Without it
    // the service starts, reports itself configured, and is never asked to send anything:
    // the bus fans out only to sinks that registered, and nothing fails visibly. See
    // `NotificationSink+Lane`.
    let directory = deviceDirectory
    await notifications.join(
      FirebaseProvider(
        service: push,
        targets: { await directory.pushTargets() },
        negotiator: codecs
      ),
      on: events
    )
  }

  /// Turning remote restart off has to stop the poll, which means rebuilding the watcher:
  /// there is nothing to reconfigure in place. The other declared read, `server_address`, is
  /// consumed live: the URL publisher reads it on every publish and the announcer pushes a
  /// changed one through `PushService.publish`, so a restart would only cost a token mint.
  func apply(_ change: SettingsChange) async throws -> ReloadAction {
    change.contains(Settings.remoteRestartEnabled.key) ? .restart : .none
  }

  func stop() async {
    await published.withdraw()
    // Leaves the shared lane rather than unregistering it: ntfy may still be on it.
    await notifications.leave(providerID: FirebaseProvider.identifier, from: events)
    await push.stop()
  }

  var health: ServiceHealth {
    get async {
      switch unavailability {
      case nil: .running
      // The gate's own answer for the same condition, so a race between the gate and the
      // start reads the way a declined gate does.
      case .notConfigured: .inactive(reason: .disabledByConfiguration)
      case .credentialsUnreadable: .failed(reason: "the Firebase credentials could not be read")
      case .projectNotFound: .failed(reason: "Google reports the Firebase project does not exist")
      }
    }
  }
}
