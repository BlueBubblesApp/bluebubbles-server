//  LicenseServiceWiringTests
//  That the licensing subsystem is actually wired, and that it is inert until it can work.
//
//  "A module is not done until the composition root calls it and a test asserts that call
//  exists." Each call is asserted by its effect, through what the composition builds: a
//  status change reaches the health reporter, a removal and a refusal reach the audit table.
//  The inertness assertion is the more important one: with no public key compiled
//  in, a shipped build must gate NOTHING. Enforcing with no way to satisfy the gate would
//  answer 402 to every caller of FaceTime, stickers and the rest, with no possible remedy.

import BBAudit
import BBBuiltIns
import BBCore
import BBDiagnostics
import BBHTTPAPI
import BBHTTPServer
import BBInterfaces
import BBLicenseModel
import BBLicenseRuntime
import BBPersistence
import BBServiceKit
import BBSettings
import BBTestHTTP
import BBTestSupport
import Foundation
import Logging
import Testing

@testable import BlueBubblesServerCore

@Suite("License service wiring")
struct LicenseServiceWiringTests {

  @Test("The license service is registered with the container")
  func registered() async throws {
    let context = try await AppContextFixture.make()
    let registry = ServiceRegistry(host: context)
    await ServerComposition.registerServices(in: registry, handlers: HandlerRegistry())
    let ids = await registry.manifests.map(\.id)
    #expect(ids.contains(BuiltInManifests.license.id))
  }

  /// No key, no service. An unlicensed install — which is almost every install — runs no
  /// licensing code at all: no timer, no network, nothing to go wrong.
  @Test("It declines to run when no license key has been entered")
  func declinesWithoutKey() async throws {
    let context = try await AppContextFixture.make()
    let service = LicenseService(host: LicenseServiceHost(context))
    #expect(await service.canRun() == false)
  }

  /// The composition root's own start list, with the setting written the way the CLI, an
  /// import or a hand edit would write it. The service is still in the set: `alwaysOn` is
  /// enforced where the registry decides what to start, not only on the screen that no
  /// longer offers the switch.
  @Test("Naming it in disabled_services does not switch it off")
  func cannotBeDisabledBySetting() async throws {
    let context = try await AppContextFixture.make()
    try await context.settings.set(
      Settings.disabledServices,
      to: DisabledServices(rawValue: BuiltInManifests.ID.license.rawValue))
    let enabled = await ServerComposition.enabledServices(settings: context.settings)
    #expect(enabled.contains(BuiltInManifests.ID.license))
  }

  /// The registry re-reads a service's health only on report, and the runtime's status
  /// moves on the Subscription page's own refresh, which never passes through the service.
  /// Without this follow, a key redeemed after a failed first check left Home reading
  /// "cannot reach the license service" for the life of the server.
  @Test("It follows the runtime's status and reports each change as a health change")
  func reportsStatusChanges() async throws {
    let context = try await AppContextFixture.make()
    let reports = HealthReports()
    let service = LicenseService(
      host: LicenseServiceHost(
        license: context.license, alerts: context.alerts, logger: context.logger,
        healthReporter: reports))
    try await service.start()

    // The start's own evaluation is the first status of the run.
    try await waitUntil("the first status to be reported") { await reports.count >= 1 }

    // A move the service does not make: a key entered and evaluated by the runtime alone,
    // which is what the Subscription page's refresh does.
    try await context.settings.set(Settings.licenseKey, to: "BB-TEST-KEY")
    await context.license.reload()
    try await waitUntil("the runtime's own move to be reported") { await reports.count >= 2 }

    await service.stop()
    #expect(await reports.ids.allSatisfy { $0 == LicenseService.id })
  }

  @Test("It watches the license key it is not allowed to read")
  func watchesTheKey() {
    // Watching is not reading: the manifest may not declare a secret, but entering a key
    // still has to restart the service so `canRun` re-evaluates.
    #expect(LicenseService.watchedSettings.contains(Settings.licenseKey.key))
    let declaredReads = BuiltInManifests.license.entitlements.contains { entitlement in
      if case .readSettings(let keys) = entitlement {
        return keys.contains(Settings.licenseKey.key)
      }
      return false
    }
    #expect(!declaredReads, "a service may never declare a read of a secret")
  }

  /// **The switch is on.** A public key is compiled in, so `HTTPService` composes a real
  /// `LicenseStage` and the eleven premium groups enforce.
  ///
  /// Pinned in both directions, so a build that stops enforcing fails here rather than
  /// shipping ungated.
  @Test("A configured build enforces, and an unlicensed server is refused")
  func configuredBuildEnforces() async throws {
    #expect(LicensePublicKey.isConfigured, "no key compiled in means nothing is gated")

    let context = try await AppContextFixture.make()
    let status = await context.license.status()
    // No key entered on this fixture, so there is no entitlement…
    #expect(status == .none)
    // …and a gated route therefore refuses, with a reason a client can act on.
    #expect(status.refusal(forRequired: .pro)?.reason == "no_license")
  }

  /// The escape hatch still works: a build that CANNOT evaluate a license gates nothing,
  /// rather than refusing everybody with no possible remedy.
  @Test("An unenforced stage gates nothing regardless of status")
  func unenforcedStillGatesNothing() async throws {
    try await LicenseStage.unenforced.check(
      .polls,
      context: APIRequestContext(method: .get, path: "/api/v2/x", routeTemplate: "/api/v2/x"))
  }

  /// The runtime reports to the audit log through the bridge the composition root hands it.
  /// An emitter nobody connected is silence rather than an error, so the shared services are
  /// built the way a server builds them and a removal is read back from the table.
  @Test("The composed license runtime records what it does in the audit log")
  func runtimeIsAudited() async throws {
    let database = try AppDatabase.inMemory(contributors: AppSchema.contributors)
    let secrets = InMemorySecretStore()
    let storage = ServerComposition.Storage(
      logSink: FileSink(
        url: FileManager.default.temporaryDirectory
          .appendingPathComponent("bb-license-audit-\(UUID().uuidString).log")),
      logger: Logger(label: "bluebubbles.test"), appDatabase: database, secrets: secrets,
      settings: try await TestSettings.store(database: database, secrets: secrets))
    let shared = await ServerComposition.makeSharedServices(storage: storage)
    let table = AuditRepository(database: database)
    await shared.auditLog.arm(store: table)

    try await shared.license.clear()

    let kinds = try await Self.recordedKinds(shared.auditLog, table)
    #expect(kinds.contains(.licenseRemoved))
  }

  /// The gate reports a refusal through the bridge `HTTPService` hands it. Served through the
  /// router that service builds, an unlicensed request to a gated route is refused AND
  /// recorded: a stage composed without its bridge refuses just the same and records nothing.
  @Test("A request the license gate refuses is recorded in the audit log")
  func refusalIsAudited() async throws {
    let password = "correct-horse-battery-staple"
    // What a default-configured server mounts beside the v1 table, the gated v2 groups among
    // them.
    let groups = await ServerComposition.routeGroups(authMode: .password, codecs: .legacyOnly())
    let context = try await AppContextFixture.make(
      password: password, additionalRouteGroups: groups)
    let audit = AuditLogService(host: AuditLogServiceHost(context))
    try await audit.start()
    var handlers = TestHTTPServer.registry()
    _ = PlaceholderHandlers.fill(into: &handlers, groups: groups)
    let service = HTTPService(host: HTTPServiceHost(context, handlers: handlers))
    let (router, _) = try await service.makeRouter()

    let listener = HTTPListener()
    try await listener.start(router: router, host: "127.0.0.1", port: 0)
    let outcome: Result<Int, any Error>
    do {
      let port = try #require(await listener.port)
      // A route every server mounts, behind the Pro floor, and refused before its helper or
      // its body is looked at.
      let reply = try await TestHTTPServer.send(
        port: port, method: "POST", path: "/api/v2/facetime/link?password=\(password)")
      outcome = .success(reply.status)
    } catch {
      outcome = .failure(error)
    }
    await listener.stop()

    let status = try outcome.get()
    #expect(status == 402)
    let kinds = try await Self.recordedKinds(context.auditLog, context.auditEvents)
    #expect(kinds.contains(.licenseRefused))
    await audit.stop()
  }

  /// The kinds the table holds once everything recorded so far is written. `drain` is a
  /// barrier down the recorder's one inbox, so a record made before it is in the table after.
  private static func recordedKinds(
    _ recorder: AuditRecorder, _ table: AuditRepository
  ) async throws -> [AuditEventKind] {
    await recorder.drain()
    return try await table.page(limit: 100, offset: 0).events.map(\.kind)
  }
}

/// The health reports a service makes, kept for the test to read: the reporter a
/// `LicenseServiceHost` is handed in place of a registry this test has not built.
private actor HealthReports: HealthChangeReporting {
  private(set) var ids: [ServiceIdentifier] = []
  var count: Int { ids.count }
  func serviceHealthDidChange(_ id: ServiceIdentifier) async { ids.append(id) }
}

/// When the first license check happens.
///
/// The long delay exists so a refresh does not compete with a server coming up, which is
/// correct whenever nothing is waiting on it. It is not correct on the one run that matters
/// most: the first after somebody enters a key, where thirty seconds of deferral is thirty
/// seconds of answering 402 to a customer who has paid.
@Suite("License first-check delay")
struct LicenseFirstCheckDelayTests {

  /// The case this exists for.
  @Test("A key with nothing behind it is checked promptly")
  func refusingChecksPromptly() {
    let delay = LicenseService.firstCheckDelay(hasKey: true, hasEntitlement: false)
    #expect(delay < .seconds(5), "a paying customer is being refused right now")
  }

  /// A server that has run before reloads its token from disk and is entitled immediately, so
  /// the refresh really is bookkeeping and really can wait.
  @Test("An entitled server defers its refresh")
  func entitledDefers() {
    let delay = LicenseService.firstCheckDelay(hasKey: true, hasEntitlement: true)
    #expect(delay >= .seconds(30))
  }

  /// Total, though the service declines to run at all without a key. A function that is only
  /// correct for the inputs its caller happens to produce is one bug away from being wrong.
  @Test("No key defers as well")
  func noKeyDefers() {
    #expect(LicenseService.firstCheckDelay(hasKey: false, hasEntitlement: false) >= .seconds(30))
    #expect(LicenseService.firstCheckDelay(hasKey: false, hasEntitlement: true) >= .seconds(30))
  }

  /// The prompt path is short, not zero: a first check still should not race the rest of
  /// start-up, and `start()` must not block on either.
  @Test("The prompt delay is short but not immediate")
  func promptIsNotZero() {
    let delay = LicenseService.firstCheckDelay(hasKey: true, hasEntitlement: false)
    #expect(delay > .zero)
  }
}
