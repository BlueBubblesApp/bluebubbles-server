//  AppModelStartTests
//  `AppModel.start`, run for real against a stub server: the order it attaches in, every way
//  it can fail, and the stop that undoes it.
//
//  The start is the app's riskiest sequence, and until it took its server through
//  `ServerFactory` and its effects on the Mac through `HostEffects` none of it could run in a
//  test: it took the Mac-wide instance lock, opened the real `app.db`, and could `exit` the
//  process. Each test here hands it a factory over in-memory storage (`StubServer`) and
//  effects that record what they were asked to do, so nothing reaches past the test process
//  and nothing contends with a server running on the same Mac.

import BBCore
import BBServiceKit
import BBSettings
import BBTestSupport
import Foundation
import Testing

@testable import BlueBubblesApp
@testable import BlueBubblesAppCore
@testable import BlueBubblesServerCore

/// Names a dependency nobody registers, so the start order cannot be resolved.
private actor DanglingDependencyService: Service {
  static var manifest: ServiceManifest {
    .minimal(id: "test.app.dangling", dependencies: [ServiceIdentifier("test.app.absent")])
  }
  init(host: AppContext) {}
  func start() async throws {}
  func stop() async {}
  var health: ServiceHealth { get async { .running } }
}

/// Holds its start until the test lets it go, so the test can look at the model mid-start.
private actor HeldService: Service {
  static let id = ServiceIdentifier("test.app.held")
  static let gate = Gate()
  static var manifest: ServiceManifest { .minimal(id: id.rawValue) }
  init(host: AppContext) {}
  func start() async throws { await Self.gate.wait() }
  func stop() async {}
  var health: ServiceHealth { get async { .running } }

  actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async {
      guard !isOpen else { return }
      await withCheckedContinuation { waiting.append($0) }
    }
    func open() {
      isOpen = true
      for continuation in waiting { continuation.resume() }
      waiting = []
    }
  }
}

@Suite("AppModel start and stop")
@MainActor
struct AppModelStartTests {

  /// What the factory was asked for, by the time each step ran.
  @MainActor
  private final class Calls {
    weak var model: AppModel?
    var built = 0
    /// What was attached at the moment `build` was called.
    var attachedAtBuild: [String] = []
  }

  private static func model(
    _ factory: ServerFactory, effects: RecordedEffects,
    launchOptions: LaunchOptions = LaunchOptions()
  ) -> AppModel {
    AppModel(
      factory: factory, launchOptions: launchOptions, host: effects.effects,
      startMinimizedWindow: StartMinimizedWindow(minimize: { _ in false }, restore: {}))
  }

  /// A factory over in-memory storage, failing at whichever step a test names.
  private static func factory(
    lock: @escaping @Sendable () throws -> Void = {},
    storage: @escaping @Sendable () async throws -> ServerComposition.Storage = {
      try await StubServer.storage()
    },
    migration: @escaping @Sendable (SettingsStore) async -> MigrationStatus = { _ in
      MigrationStatus(steps: [])
    },
    build: @escaping @Sendable (ServerComposition.Storage) async throws -> RunningServer = {
      try await StubServer.build(over: $0)
    }
  ) -> ServerFactory {
    ServerFactory(
      acquireInstanceLock: lock,
      prepareStorage: { _ in try await storage() },
      migrationStatus: migration,
      build: { storage, _ in try await build(storage) })
  }

  /// An install whose settings import has not been settled: the one step that blocks a start.
  private nonisolated static let blockingMigration = MigrationStatus(steps: [
    MigrationStepStatus(step: .settings, state: .pending, hasArtifact: true, isUnlocked: true)
  ])

  private static func failure(_ model: AppModel) -> String? {
    if case .failed(let reason) = model.phase { return reason }
    return nil
  }

  // MARK: - The whole start

  @Test("A start attaches in order, runs, and a stop undoes every attach")
  func startsAndStops() async throws {
    let effects = RecordedEffects()
    let model = Self.model(Self.factory(), effects: effects)

    model.beginStart()
    await model.settleStart()

    #expect(model.phase == .running)
    #expect(model.startupStage == nil)
    // The order IS the contract: storage's children before the gate, settings before the
    // start delay, the composition's own stop recorded right after settings so it runs
    // before settings detaches, the health follow before the services start, and everything
    // that reads a running server after it.
    #expect(
      model.attachments.names == [
        "OnboardingModel", "HomeModel", "ArchiveModel",
        "SettingsModel", "server", "UpdatesModel", "SparkleUpdater", "IntegrationsModel",
        "ServiceStateModel",
        "PermissionsModel", "AlertsModel", "appearance", "ToolsModel", "WebhooksModel",
        "TableVersionsModel", "AccessControlModel", "MCPClientsModel", "MetricsModel",
        "FirebaseSetupModel",
        "HomeModel",
      ])
    #expect(model.settings.isAvailable)
    #expect(model.serverAdmin != nil)
    #expect(effects.dockApplications > 0)
    // `auto_lock_mac` is off by default, and the effect is a recording either way.
    #expect(effects.locks == 0)
    #expect(effects.terminations.isEmpty)

    await model.stop()
    #expect(model.phase == .idle)
    #expect(model.attachments.names.isEmpty)
    #expect(!model.settings.isAvailable)
    #expect(model.serverAdmin == nil)
    #expect(model.serviceState.healths.isEmpty)
    #expect(model.accessControl.snapshot == nil)
    #expect(model.shutdownTarget.current == nil)
  }

  @Test("The health follow runs while the services come up, and names the one in flight")
  func namesTheServiceInFlight() async throws {
    let effects = RecordedEffects()
    let model = Self.model(
      Self.factory(build: {
        try await StubServer.build(over: $0) { await $0.register(HeldService.self) }
      }), effects: effects)

    model.beginStart()
    try await waitUntil("the start to name the held service") {
      model.startupStage == .startingServices(name: HeldService.id.rawValue)
    }
    #expect(model.phase == .starting)

    await HeldService.gate.open()
    await model.settleStart()
    #expect(model.phase == .running)
    #expect(model.startupStage == nil)
    await model.stop()
  }

  // MARK: - Failures

  @Test("The launch agent meeting a running copy exits 0 and attaches nothing")
  func agentMeetingARunningCopyExits() async {
    let effects = RecordedEffects()
    effects.isAgentProcess = true
    let model = Self.model(
      Self.factory(lock: {
        throw SingleInstanceLock.AlreadyRunning(existingPID: nil, path: "/nonexistent")
      }), effects: effects)

    model.beginStart()
    await model.settleStart()

    #expect(effects.terminations == [EXIT_SUCCESS])
    #expect(model.attachments.names.isEmpty)
    #expect(Self.failure(model) == nil)
  }

  @Test("A person's copy meeting a running one fails the start and says why")
  func personMeetingARunningCopyFails() async {
    let effects = RecordedEffects()
    let model = Self.model(
      Self.factory(lock: {
        throw SingleInstanceLock.AlreadyRunning(existingPID: nil, path: "/nonexistent")
      }), effects: effects)

    model.beginStart()
    await model.settleStart()

    #expect(effects.terminations.isEmpty)
    #expect(Self.failure(model)?.contains("already running") == true)
    #expect(model.startupStage == nil)
  }

  @Test("Storage that will not open fails the start with nothing attached")
  func storageRefusalFails() async {
    let model = Self.model(
      Self.factory(storage: { throw StubRefusal(step: "storage") }), effects: RecordedEffects())

    model.beginStart()
    await model.settleStart()

    #expect(Self.failure(model) != nil)
    #expect(model.attachments.names.isEmpty)
  }

  @Test("A build that fails lets go of what storage attached, and can be retried")
  func buildRefusalDetachesStorage() async throws {
    let calls = Calls()
    let model = Self.model(
      Self.factory(build: { @MainActor [calls] _ in
        calls.built += 1
        calls.attachedAtBuild = calls.model?.attachments.names ?? []
        throw StubRefusal(step: "build")
      }), effects: RecordedEffects())
    calls.model = model

    model.beginStart()
    await model.settleStart()

    #expect(calls.built == 1)
    #expect(calls.attachedAtBuild == ["OnboardingModel", "HomeModel", "ArchiveModel"])
    #expect(Self.failure(model) != nil)
    #expect(model.attachments.names.isEmpty)
    #expect(!model.settings.isAvailable)

    // A failed start leaves the phase able to start again.
    #expect(model.phase.canStart)
    model.beginStart()
    await model.settleStart()
    #expect(calls.built == 2)
  }

  @Test("Services that refuse to start stop the composition and detach everything")
  func serviceRefusalUnwinds() async {
    let model = Self.model(
      Self.factory(build: {
        try await StubServer.build(over: $0) {
          await $0.register(DanglingDependencyService.self)
        }
      }), effects: RecordedEffects())

    model.beginStart()
    await model.settleStart()

    #expect(Self.failure(model) != nil)
    #expect(model.attachments.names.isEmpty)
    #expect(model.shutdownTarget.current == nil)
    #expect(model.serviceState.healths.isEmpty)
  }

  // MARK: - The migration gate

  @Test("An install waiting to be adopted stops at the wizard, holding only storage")
  func migrationGateStopsAtTheWizard() async {
    let calls = Calls()
    let model = Self.model(
      Self.factory(
        migration: { _ in Self.blockingMigration },
        build: { @MainActor [calls] in
          calls.built += 1
          return try await StubServer.build(over: $0)
        }), effects: RecordedEffects())

    model.beginStart()
    await model.settleStart()

    #expect(model.phase == .migrationRequired)
    #expect(calls.built == 0)
    #expect(model.migration.isPresented)
    #expect(
      model.attachments.names == ["OnboardingModel", "HomeModel", "ArchiveModel", "MigrationModel"])

    // No server, so a stop has nothing to stop, and the wizard keeps what it holds.
    await model.stop()
    #expect(model.phase == .migrationRequired)
    #expect(model.attachments.names.count == 4)
  }

  /// Every Start button runs `performPrimaryAction`; in this phase it re-opens the wizard
  /// rather than re-running the gate that just refused.
  @Test("The Start button in a waiting adoption re-opens the wizard and starts nothing")
  func primaryActionReopensTheWizard() async {
    let calls = Calls()
    let model = Self.model(
      Self.factory(
        migration: { _ in Self.blockingMigration },
        build: { @MainActor [calls] in
          calls.built += 1
          return try await StubServer.build(over: $0)
        }), effects: RecordedEffects())
    model.beginStart()
    await model.settleStart()
    model.migration.isPresented = false

    #expect(model.phase.primaryAction == .finishSetup)
    await model.performPrimaryAction()
    await model.settleStart()

    #expect(model.migration.isPresented)
    #expect(model.phase == .migrationRequired)
    #expect(calls.built == 0)
  }

  @Test("A headless launch with an install waiting fails rather than starting on defaults")
  func headlessMigrationFails() async {
    var options = LaunchOptions()
    options.isHeadless = true
    let model = Self.model(
      Self.factory(migration: { _ in Self.blockingMigration }), effects: RecordedEffects(),
      launchOptions: options)

    model.beginStart()
    await model.settleStart()

    #expect(Self.failure(model) != nil)
    #expect(!model.migration.isPresented)
    #expect(model.attachments.names.isEmpty)
  }

  @Test("Finishing setup with no server does nothing, and with one tells it")
  func finishSetupReachesTheServer() async {
    let model = Self.model(Self.factory(), effects: RecordedEffects())
    await model.finishSetup()

    model.beginStart()
    await model.settleStart()
    #expect(model.phase == .running)
    await model.finishSetup()
    await model.stop()
  }
}
