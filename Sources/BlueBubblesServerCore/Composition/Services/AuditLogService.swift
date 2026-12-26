//  AuditLogService
//  The switch on the audit log, and the owner of everything that runs while it is on.
//
//  The recorder that every emitter holds exists whether or not this service does; what this
//  service adds is a reason for it to keep anything. On start it arms the recorder with the
//  table and, when forwarding is configured, a syslog forwarder; on stop it disarms it, and
//  the recorder goes back to dropping. So "switch the audit log off" is this service stopping
//  and nothing else: no other service restarts and no emitter is told.
//
//  Three things run for as long as the service does:
//
//    - the retention sweep, once at start and once a day, so the table has a ceiling;
//    - the health follower, which turns the registry's snapshots into `service.started`,
//      `service.stopped` and `service.failed` records for every OTHER service: a transition
//      the registry performs is not visible to the service it performs it on, so the one
//      service that watches the whole table has to write them;
//    - the forwarder, whose state changes become one alert and one record each way.
//
//  Every field is read once, at start. A change to any of them restarts the service, which
//  re-reads them; there is no live reconfiguration, because the forwarder's connection and
//  the recorder's exporters are built from those fields and rebuilding them IS a restart.
//
//  See `docs/AUDIT_LOG.md`.

import BBAudit
import BBBuiltIns
import BBCore
import BBDiagnostics
import BBInterfaces
import BBPersistence
import BBServiceKit
import BBSettings
import Foundation
import Logging

/// What the audit log is built from: the recorder it arms, the table it keeps, and the
/// registry's view of every service, whose transitions it records.
///
/// A value rather than a composition of capabilities, so the service is built in a test from
/// a recorder and a database rather than from a whole server.
struct AuditLogServiceHost: Sendable {
  let auditLog: AuditRecorder
  let appDatabase: AppDatabase
  /// Asked for this service's own scope.
  let scopes: any ScopedSettingsProviding
  let alerts: AlertCenter
  /// Every service's health now, for the first comparison a transition is recorded against.
  let serviceHealth: @Sendable () async -> [ServiceIdentifier: ServiceHealth]
  /// Every snapshot from now on, or nil when the registry has gone, which is only ever after
  /// the server has stopped.
  let serviceHealthChanges: @Sendable () async -> AsyncStream<[ServiceIdentifier: ServiceHealth]>?
  /// Told whenever `health` moves on its own: the store refusing or recovering, the receiver
  /// failing or coming back. The registry would only notice on its next liveness sweep.
  let healthReporter: any HealthChangeReporting
}

extension AuditLogServiceHost {
  /// The composition root's projection.
  init(_ context: AppContext) {
    self.init(
      auditLog: context.auditLog, appDatabase: context.appDatabase, scopes: context,
      alerts: context.alerts,
      serviceHealth: { [control = context.control] in await control.serviceHealth() },
      serviceHealthChanges: { [control = context.control] in
        await control.serviceHealthChanges()
      },
      healthReporter: context)
  }
}

actor AuditLogService: Service, ConfigurableService {

  static let manifest = BuiltInManifests.auditLog

  typealias Host = AuditLogServiceHost

  /// The dedupe keys of the two alerts this service raises. A prefix dismissal clears each.
  static let forwardingAlertKey = AlertKey.auditForwardingFailing
  static let storageAlertKey = AlertKey.auditStorageFailing

  private let host: Host
  private let recorder: AuditRecorder
  private let repository: AuditRepository
  private let scoped: ScopedSettings
  private let alerts: AlertCenter
  private let healthReporter: any HealthChangeReporting
  private let logger = Logger(label: "bluebubbles.audit")

  private var retention = AuditRetentionPolicy.default
  private var forwardingTransport: SyslogTransportKind?
  private var forwardingFailure: String?
  /// Why the store is refusing records, while it is.
  private var storageFailure: String?
  private let sweep = OwnedTask()
  private let follower = OwnedTask()
  private var lastKnownHealth: [ServiceIdentifier: ServiceHealth] = [:]

  init(host: Host) {
    self.host = host
    self.recorder = host.auditLog
    self.repository = AuditRepository(database: host.appDatabase)
    self.scoped = host.scopes.scopedSettings(for: Self.manifest)
    self.alerts = host.alerts
    self.healthReporter = host.healthReporter
  }

  /// The manifest's own fields, secrets included.
  ///
  /// `manifestWatchedSettings` is built from declared entitlements and this service declares
  /// no `readSettings`: its configuration is its own namespace, which the scope grants
  /// without one. The TLS fields are in the set because a replaced certificate has to rebuild
  /// the connection like any other field.
  // MARK: - Lifecycle

  func start() async throws {
    retention = AuditRetentionPolicy(storedDays: await scoped.own(\AuditLogFields.retentionDays))
    let recordsReads = await scoped.own(\AuditLogFields.recordReads)

    let exporters = await forwardingExporters()

    storageFailure = nil
    await recorder.arm(
      store: repository, exporters: exporters,
      onStoreState: { [weak self] state in await self?.storeStateChanged(state) })
    recorder.setRecordsReadRequests(recordsReads)
    logger.info(
      "Audit log recording",
      metadata: [
        "retentionDays": .stringConvertible(retention.days),
        "forwarding": .string(forwardingTransport?.rawValue ?? "off"),
        "recordsReads": .stringConvertible(recordsReads),
      ])

    // Waited for, so the start is the first row of the run whatever else is being recorded
    // while the service comes up.
    await recorder.recordNow(
      AuditEvent(
        kind: .recordingStarted,
        subject: .service(Self.manifest.id.rawValue),
        summary: "Audit recording started; records \(retention.summary).",
        metadata: [
          "retention_days": .int(retention.days),
          "forwarding": .string(forwardingTransport?.rawValue ?? "off"),
          "records_reads": .bool(recordsReads),
        ]
      ))

    // The sweep runs BEFORE its first sleep, so a server that was off past a retention
    // boundary trims on the way up rather than tomorrow.
    sweep.runPeriodically(every: AuditRetentionPolicy.sweepInterval) { [weak self] in
      await self?.applyRetention()
    }

    // Subscribed BEFORE the first snapshot so no health transition between snapshot and loop
    // is missed, and the snapshot itself runs inside the follower task so `start()` never
    // blocks startup waiting on every other service's `health` getter.
    // Nil only once the registry has gone, and then the follower has nothing to follow.
    let changes = await host.serviceHealthChanges()
    let readHealth = host.serviceHealth
    follower.run { [weak self] in
      guard let changes else { return }
      let initial = await readHealth()
      guard !Task.isCancelled else { return }
      await self?.seedKnownHealth(initial)
      for await snapshot in changes {
        guard !Task.isCancelled else { return }
        await self?.healthDidChange(to: snapshot)
      }
    }
  }

  func stop() async {
    // Waited for, so no lifecycle row lands after the stop row below.
    await follower.stop()
    // Waited for: a sweep stops between batches and records what it removed, which has to
    // land before the stop does.
    await sweep.stop()
    // Queued BEFORE the recorder disarms, and waited for, so the stop is the last row the run
    // writes and reaches the receiver with everything before it. The counts of refusals still
    // inside their window are written first, for the same reason.
    await recorder.closeRepeatWindows()
    await recorder.recordNow(
      AuditEvent(
        kind: .recordingStopped,
        subject: .service(Self.manifest.id.rawValue),
        summary: "Audit recording stopped."
      ))
    await recorder.disarm()
    forwardingTransport = nil
    forwardingFailure = nil
    storageFailure = nil
    await alerts.dismiss(dedupeKeyPrefix: Self.forwardingAlertKey)
    await alerts.dismiss(dedupeKeyPrefix: Self.storageAlertKey)
  }

  func apply(_ change: SettingsChange) async throws -> ReloadAction { .restart }

  var health: ServiceHealth {
    get async {
      // The store first: a receiver that is down loses nothing, a store that is down does.
      if let storageFailure {
        return .degraded(reason: "Audit records are not being stored. \(storageFailure)")
      }
      if let forwardingFailure {
        return .degraded(reason: .custom(forwardingFailure))
      }
      return sweep.isRunning ? .running : .stopped
    }
  }

  /// The sweep is the one thing that can quietly stop; without it the table grows for ever.
  var isAlive: Bool { get async { sweep.isRunning } }

  // MARK: - Configuration

  /// Where records are forwarded, from the manifest's fields, or nil when no receiver is
  /// named. The three PEM fields come from the Keychain by way of the store, which routes a
  /// secret key there; an unreadable Keychain reads as empty, and the forwarder then reports
  /// the handshake failure that follows, which is the right place for it to surface.
  /// The syslog forwarder, when forwarding is on and has somewhere to go. Sets
  /// `forwardingTransport` and `forwardingFailure` for this run.
  private func forwardingExporters() async -> [any AuditExporter] {
    forwardingTransport = nil
    forwardingFailure = nil
    guard await scoped.own(\AuditLogFields.syslogEnabled) else { return [] }
    guard let destination = await syslogDestination() else {
      // Switched on with nowhere to send to. Not a failure to start: the local copy is
      // the record and it still works. Said once, where the person can act on it.
      forwardingFailure = "No syslog receiver is set."
      await alerts.raise(
        UserAlert(
          severity: .warning,
          title: "Audit records are not being forwarded",
          body: "Syslog forwarding is on but no receiver is set. Enter the receiver's "
            + "address in the Audit Log integration, or switch forwarding off.",
          source: .auditLog,
          actions: [.openSettings(.features)],
          dedupeKey: Self.forwardingAlertKey,
          isDurable: false
        ))
      return []
    }
    forwardingTransport = destination.transport
    return [
      SyslogForwarder(
        destination: destination,
        hostname: Self.hostname(),
        softwareVersion: Self.softwareVersion,
        onStateChange: { [weak self] state in await self?.forwardingStateChanged(state) }
      )
    ]
  }

  private func syslogDestination() async -> SyslogDestination? {
    let host = await scoped.own(\AuditLogFields.syslogHost).trimmingCharacters(in: .whitespaces)
    guard !host.isEmpty else { return nil }
    let port = await scoped.own(\AuditLogFields.syslogPort)
    return SyslogDestination(
      host: host,
      port: port,
      transport: SyslogTransportKind.parse(await scoped.own(\AuditLogFields.syslogTransport)),
      facility: SyslogFacility.parse(await scoped.own(\AuditLogFields.syslogFacility)),
      tls: SyslogTLSMaterial(
        trustedCertificatePEM: await scoped.own(\AuditLogFields.syslogTrustedCertificate),
        clientCertificatePEM: await scoped.own(\AuditLogFields.syslogClientCertificate),
        clientPrivateKeyPEM: await scoped.own(\AuditLogFields.syslogClientPrivateKey)
      )
    )
  }

  /// This Mac's name as the kernel has it, for the syslog `HOSTNAME` field. Not
  /// `ProcessInfo.hostName`, which can wait on a DNS lookup to answer.
  static func hostname() -> String {
    var buffer = [CChar](repeating: 0, count: 256)
    guard gethostname(&buffer, buffer.count) == 0 else { return "localhost" }
    let name = String(
      decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    return name.isEmpty ? "localhost" : name
  }

  /// This build's version, for the syslog `origin` element. Nil from a bare `swift run`,
  /// which has no bundle to read.
  static var softwareVersion: String? { AppVersion.bundled }

  // MARK: - Retention

  func applyRetention(now: Date = Date()) async {
    guard let cutoff = retention.cutoff(now: now) else { return }
    do {
      let deleted = try await repository.deleteOlderThan(cutoff)
      guard deleted > 0 else { return }
      logger.info(
        "Audit retention applied",
        metadata: [
          "deleted": .stringConvertible(deleted),
          "retentionDays": .stringConvertible(retention.days),
        ])
      // Waited for, so a sweep cut short by `stop` is recorded before the stop is.
      await recorder.recordNow(
        AuditEvent(
          kind: .retentionApplied,
          actor: .system(component: Self.manifest.id.rawValue),
          summary: "\(deleted) audit records older than \(retention.days) days were removed.",
          metadata: [
            "deleted_count": .int(deleted),
            "retention_days": .int(retention.days),
            "cutoff": .string(AuditTimestamp.string(from: cutoff)),
          ]
        ))
    } catch {
      logger.error(
        "Could not apply audit retention",
        metadata: ["error": .string(String(describing: error))])
    }
  }

  // MARK: - Other services

  /// Which transitions become records. Off the actor so the diff can be asserted without a
  /// registry: `starting` is a transition in progress and writes nothing; `degraded` is
  /// running with a complaint, so it is not a stop; a repeated `failed` with the same reason
  /// is one failure, not two.
  enum HealthTransition: Equatable {
    case started
    case stopped
    case failed(reason: String)

    static func between(_ previous: ServiceHealth?, _ current: ServiceHealth)
      -> HealthTransition?
    {
      switch current {
      case .starting:
        return nil
      case .running, .degraded:
        return previous.map(isUp) == true ? nil : .started
      case .stopped, .inactive, .waiting:
        return previous.map(isUp) == true ? .stopped : nil
      case .failed(let reason):
        if case .failed(let before)? = previous, before == reason { return nil }
        return .failed(reason: reason.sentence)
      }
    }

    private static func isUp(_ health: ServiceHealth) -> Bool {
      switch health {
      case .running, .degraded: true
      case .stopped, .starting, .failed, .inactive, .waiting: false
      }
    }
  }

  private func seedKnownHealth(_ snapshot: [ServiceIdentifier: ServiceHealth]) {
    lastKnownHealth = snapshot
  }

  private func healthDidChange(to snapshot: [ServiceIdentifier: ServiceHealth]) {
    let previous = lastKnownHealth
    lastKnownHealth = snapshot
    for (id, health) in snapshot where id != Self.id {
      guard let transition = HealthTransition.between(previous[id], health) else { continue }
      let name = BuiltInManifests.all.first { $0.id == id }?.name ?? id.rawValue
      let kind: AuditEventKind
      let summary: String
      var metadata: [String: JSONValue] = ["service_name": .string(name)]
      var outcome = AuditOutcome.success
      switch transition {
      case .started:
        kind = .serviceStarted
        summary = "\(name) started."
      case .stopped:
        kind = .serviceStopped
        summary = "\(name) stopped."
      case .failed(let reason):
        kind = .serviceFailed
        summary = "\(name) failed: \(reason)"
        metadata["reason"] = .string(reason)
        outcome = .failure
      }
      recorder.record(
        AuditEvent(
          kind: kind,
          outcome: outcome,
          actor: .system(component: "service-registry"),
          subject: .service(id.rawValue),
          summary: summary,
          metadata: metadata
        ))
    }
  }

  // MARK: - Storage

  /// The store refusing records, or accepting them again. One alert per outage, raised at
  /// `error` because records past the recorder's cap are lost while it lasts, and cleared on
  /// recovery, when the recorder writes the `audit.events_dropped` count itself.
  private func storeStateChanged(_ state: AuditStoreState) async {
    switch state {
    case .refusing(let reason):
      storageFailure = reason
      await alerts.raise(
        UserAlert(
          severity: .error,
          title: "Audit records are not being stored",
          body: "\(reason) Up to \(AuditRecorder.maximumPending.formatted()) records are held "
            + "and written once the database accepts them again; past that the oldest are "
            + "lost, and the loss is recorded.",
          source: .auditLog,
          dedupeKey: Self.storageAlertKey,
          isDurable: false
        ))
    case .storing:
      storageFailure = nil
      await alerts.dismiss(dedupeKeyPrefix: Self.storageAlertKey)
    }
    await healthReporter.serviceHealthDidChange(Self.id)
  }

  // MARK: - Forwarding

  private func forwardingStateChanged(_ state: SyslogForwardingState) async {
    let transport = forwardingTransport?.rawValue ?? "off"
    switch state {
    case .idle:
      return
    case .failing(let reason):
      let wasFailing = forwardingFailure != nil
      forwardingFailure = reason
      await alerts.raise(
        UserAlert(
          severity: .warning,
          title: "Audit records are not reaching the syslog receiver",
          body: "\(reason) Records are kept locally and will be forwarded once the receiver "
            + "is reachable again.",
          source: .auditLog,
          actions: [.openSettings(.features)],
          dedupeKey: Self.forwardingAlertKey,
          isDurable: false
        ))
      // One record per outage, not one per retry: the forwarder reports every change of
      // reason, and a receiver that is down produces a new reason each time the error text
      // carries a different port or timing.
      await healthReporter.serviceHealthDidChange(Self.id)
      guard !wasFailing else { return }
      recorder.record(
        AuditEvent(
          kind: .forwardingFailed,
          outcome: .failure,
          actor: .system(component: Self.manifest.id.rawValue),
          summary: "Audit records stopped reaching the syslog receiver.",
          metadata: ["transport": .string(transport), "reason": .string(reason)]
        ))
    case .connected:
      guard forwardingFailure != nil else { return }
      forwardingFailure = nil
      await alerts.dismiss(dedupeKeyPrefix: Self.forwardingAlertKey)
      await healthReporter.serviceHealthDidChange(Self.id)
      recorder.record(
        AuditEvent(
          kind: .forwardingRestored,
          actor: .system(component: Self.manifest.id.rawValue),
          summary: "Audit records are reaching the syslog receiver again.",
          metadata: ["transport": .string(transport)]
        ))
    }
  }
}
