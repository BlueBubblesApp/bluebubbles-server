//  ServiceHostFixture
//  The parts a service's host value is built from, without a container.
//
//  A service whose `Host` is a value (`ProxyServiceHost`, `NetworkPathServiceHost` and the
//  rest) can be built in a test from exactly the things it reaches. This is those things,
//  in memory: the app database, a settings store and the scopes over it, an inert audit
//  recorder, an alert center, a tool manager over a temporary root, a throwaway daemon ledger. A suite about one service builds its host from
//  here; a suite about the JOIN (that the container hands a service the same instance the
//  routes read) projects it from `AppContextFixture` instead, because that is what it tests.
//
//  See `Tests/CompositionTests/AppContextFixture.swift`.

import BBAudit
import BBBuiltIns
import BBDiagnostics
import BBPersistence
import BBProxy
import BBServiceKit
import BBSettings
import BBSystem
import BBTestCore
import BBTestSupport
import BBTooling
import Foundation
import Logging

@testable import BlueBubblesServerCore

/// One service's worth of in-memory parts.
struct ServiceHostFixture: Sendable {
  /// Every table the server keeps, in memory.
  let appDatabase: AppDatabase
  let settings: SettingsStore
  /// Inert until a service arms it, as the container's is.
  let auditLog = AuditRecorder()
  let alerts = AlertCenter()
  let logger = Logger(label: "bluebubbles.test.service")
  /// A temporary root and an empty prefix list, for the reason `AppContextFixture` gives: the
  /// default reads and writes the real Tools directory and probes this Mac's programs.
  let tools: ToolManager
  let clientActivity = ClientActivityTracker()
  let networkPath = NetworkPathObserver()
  /// A throwaway, never the installation's: see `SharedServices.daemonLedger`.
  let daemonLedger = DaemonLedger(
    file: FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-daemons-\(UUID().uuidString).json"))

  static func make() async throws -> ServiceHostFixture {
    let database = try AppDatabase.inMemory(contributors: AppSchema.contributors)
    let network = FakeHTTPTransport.unreachable()
    return ServiceHostFixture(
      appDatabase: database,
      settings: try await TestSettings.store(database: database),
      tools: ToolManager(
        store: ToolStore(
          root: FileManager.default.temporaryDirectory
            .appendingPathComponent("bb-fixture-tools-\(UUID().uuidString)", isDirectory: true)
        ),
        transport: network,
        discovery: ToolDiscovery(prefixes: [])))
  }

  /// The settings narrowed to a manifest, as the container narrows them.
  var scopes: any ScopedSettingsProviding { Scopes(store: settings, logger: logger) }

  /// Stores the address and announces nothing: no registry, no lifecycle, no clients.
  var serverAddressPublisher: ServerAddressPublisher {
    ServerAddressPublisher(settings: settings, announce: { _ in }, logger: logger)
  }

  private struct Scopes: ScopedSettingsProviding {
    let store: SettingsStore
    let logger: Logger
    func scopedSettings(for manifest: ServiceManifest) -> ScopedSettings {
      ScopedSettings(
        store: store, manifest: manifest, secretKeys: BuiltInManifests.secretKeys,
        logger: logger)
    }
  }
}

/// A health report goes nowhere: no registry is listening.
struct UnheardHealthReports: HealthChangeReporting {
  func serviceHealthDidChange(_ id: ServiceIdentifier) async {}
}

extension ProxyServiceHost {
  /// A connection method's host over the fixture's parts.
  init(
    _ parts: ServiceHostFixture,
    healthReporter: any HealthChangeReporting = UnheardHealthReports()
  ) {
    self.init(
      scopes: parts.scopes, alerts: parts.alerts, logger: parts.logger, tools: parts.tools,
      daemonLedger: parts.daemonLedger, clientActivity: parts.clientActivity,
      healthReporter: healthReporter, networkPath: parts.networkPath,
      serverAddressPublisher: parts.serverAddressPublisher)
  }
}

extension AuditLogServiceHost {
  /// The audit log's host over the fixture's parts, with no registry behind it: no service's
  /// health to compare against, and no stream of changes.
  init(
    _ parts: ServiceHostFixture,
    healthReporter: any HealthChangeReporting = UnheardHealthReports()
  ) {
    self.init(
      auditLog: parts.auditLog, appDatabase: parts.appDatabase, scopes: parts.scopes,
      alerts: parts.alerts, serviceHealth: { [:] }, serviceHealthChanges: { nil },
      healthReporter: healthReporter)
  }
}

extension NetworkPathServiceHost {
  /// The observer service's host over the fixture's parts.
  init(_ parts: ServiceHostFixture) {
    self.init(networkPath: parts.networkPath, logger: parts.logger)
  }
}
