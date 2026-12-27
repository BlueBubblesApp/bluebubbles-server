//  OnboardingSessionTests
//  What Continue does, step by step, against a real settings store.
//
//  The rules each step decides on are `OnboardingFlowTests`'; these are the SEQUENCE the
//  button runs, which sat on the view where nothing could reach it: the password is saved on
//  the way out of the password step and a refusal keeps the step up, the gate is asked again
//  after the missing fields are re-read on the way out of the connection step, a working
//  password is never cleared by an empty field, arriving at the last step proposes Start at
//  Login and the update check only where neither was ever set, and the last step records a
//  skipped permission before it finishes.

import BBAuth
import BBBuiltIns
import BBCore
import BBPersistence
import BBSettings
import BBTestSupport
import Foundation
import Testing

@testable import BlueBubblesApp
@testable import BlueBubblesAppCore

@Suite("Onboarding session")
@MainActor
struct OnboardingSessionTests {

  /// What the session's doors were asked to do.
  @MainActor
  final class Calls {
    var missingFieldReads = 0
    var skipped: [[String]] = []
    var finished = 0
    var existing: OnboardingSession.ExistingState? = nil
    /// The MCP service's switch, or nil for no server.
    var mcpEnabled: Bool? = nil
    /// Every write the session asked of the switch.
    var mcpWrites: [Bool] = []
    /// False to stand in for a write the server refused.
    var acceptsMCPWrites = true
    /// Where the MCP step's token is minted. Unattached unless a test attaches it.
    let mcpClients = MCPClientsModel()
  }

  private static func defaults() -> UserDefaults {
    let name = "onboarding-session-tests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  private static func session(
    _ calls: Calls, settings: SettingsModel, onboarding: OnboardingModel
  ) -> OnboardingSession {
    OnboardingSession(
      doors: .init(
        settingsModel: settings, onboarding: onboarding,
        readMissingFields: { calls.missingFieldReads += 1 },
        recordPermissionSkip: { calls.skipped.append($0) },
        finishSetup: { calls.finished += 1 },
        existingState: { calls.existing },
        isMCPEnabled: { calls.mcpEnabled },
        setMCPEnabled: { isOn in
          calls.mcpWrites.append(isOn)
          if calls.acceptsMCPWrites { calls.mcpEnabled = isOn }
        },
        mintMCPToken: { try await calls.mcpClients.create($0) }))
  }

  private static func attachedSettings() async throws -> SettingsModel {
    let settings = SettingsModel()
    await settings.attach(try await TestSettings.store())
    return settings
  }

  /// The plan for a desktop client, walked to `step`.
  private static func at(_ step: OnboardingStep.ID) -> OnboardingModel {
    let onboarding = OnboardingModel(defaults: defaults())
    onboarding.selections.goals = [.desktop]
    while onboarding.current.id != step, !onboarding.isAtEnd { onboarding.advance() }
    return onboarding
  }

  @Test("Leaving the password step saves the password, then moves on")
  func passwordStepSaves() async throws {
    let calls = Calls()
    let settings = try await Self.attachedSettings()
    let onboarding = Self.at(.password)
    #expect(onboarding.current.id == .password)
    let session = Self.session(calls, settings: settings, onboarding: onboarding)
    session.password = "Strong-Test-Passphrase-42"

    await session.advance(gateIsOpen: { true }, unmetRequired: { [] })

    #expect(try await settings.secret(Settings.password).map { !$0.isEmpty } == true)
    #expect(session.hasStoredPassword)
    // The port is not setup's to write: it keeps whatever is stored.
    #expect(try await settings.get(Settings.socketPort) == Settings.socketPort.defaultValue)
    #expect(onboarding.current.id == .connection)
  }

  @Test("A password the store refuses keeps the step up, with the store's reason")
  func refusedPasswordKeepsTheStep() async throws {
    let calls = Calls()
    let settings = try await Self.attachedSettings()
    let onboarding = Self.at(.password)
    let session = Self.session(calls, settings: settings, onboarding: onboarding)
    session.password = "short"

    await session.advance(gateIsOpen: { true }, unmetRequired: { [] })

    #expect(onboarding.current.id == .password)
    #expect(session.saveError != nil)
  }

  /// The service form inside the step saves on focus loss, which the Continue click causes;
  /// the gate has to be asked after that, not from the last render.
  @Test("A gate that closes after the fields are re-read keeps the step up")
  func gateIsAskedAgain() async throws {
    let calls = Calls()
    let settings = try await Self.attachedSettings()
    let onboarding = Self.at(.connection)
    let session = Self.session(calls, settings: settings, onboarding: onboarding)

    await session.advance(gateIsOpen: { calls.missingFieldReads == 0 }, unmetRequired: { [] })

    #expect(calls.missingFieldReads == 1)
    #expect(onboarding.current.id == .connection)
  }

  @Test("An empty field leaves a stored password alone")
  func emptyFieldKeepsThePassword() async throws {
    let calls = Calls()
    let settings = try await Self.attachedSettings()
    try await settings.set(Settings.password, to: "Strong-Test-Passphrase-42")
    let onboarding = Self.at(.password)
    let session = Self.session(calls, settings: settings, onboarding: onboarding)
    await session.readStoredPassword()
    #expect(session.hasStoredPassword)
    #expect(session.passwordRejection == nil)

    await session.advance(gateIsOpen: { true }, unmetRequired: { [] })

    #expect(
      try await settings.secret(Settings.password).map { $0.isEmpty } == false,
      "the empty field cleared a working password")
  }

  @Test("Finishing records a skipped permission, completes, and starts the server")
  func finishing() async throws {
    let calls = Calls()
    let settings = try await Self.attachedSettings()
    let onboarding = OnboardingModel(defaults: Self.defaults())
    onboarding.selections.goals = [.webhooks]
    while !onboarding.isAtEnd { onboarding.advance() }
    let session = Self.session(calls, settings: settings, onboarding: onboarding)

    await session.advance(gateIsOpen: { true }, unmetRequired: { ["fullDiskAccess"] })

    #expect(calls.skipped == [["fullDiskAccess"]])
    #expect(onboarding.isComplete)
    #expect(calls.finished == 1)
  }

  /// A walk on the step before the last, so the session's Continue arrives at it.
  private static func beforeFinish() -> OnboardingModel {
    let onboarding = OnboardingModel(defaults: defaults())
    onboarding.selections.goals = [.webhooks]
    while !onboarding.isAtEnd { onboarding.advance() }
    onboarding.back()
    return onboarding
  }

  @Test("Arriving at the last step switches Start at Login and the update check on")
  func keepRunningProposed() async throws {
    let settings = try await Self.attachedSettings()
    let onboarding = Self.beforeFinish()
    let session = Self.session(Calls(), settings: settings, onboarding: onboarding)

    await session.advance(gateIsOpen: { true }, unmetRequired: { [] })

    #expect(onboarding.current.id == .finish)
    #expect(try await settings.get(Settings.autoStartMethod) == .loginItem)
    #expect(try await settings.get(Settings.checkForUpdates))
    #expect(session.readProblem == nil)
  }

  @Test("A switch the person turned off stays off on a later walk")
  func keepRunningRespectsAnAnswer() async throws {
    let settings = try await Self.attachedSettings()
    try await settings.set(Settings.autoStartMethod, to: AutoStartMethod.none)
    try await settings.set(Settings.checkForUpdates, to: false)
    let onboarding = Self.beforeFinish()
    let session = Self.session(Calls(), settings: settings, onboarding: onboarding)

    await session.advance(gateIsOpen: { true }, unmetRequired: { [] })

    #expect(try await settings.get(Settings.autoStartMethod) == AutoStartMethod.none)
    #expect(try await settings.get(Settings.checkForUpdates) == false)
  }

  @Test("A migrated Start at Login that was never decided counts as unset")
  func legacyUnsetIsProposed() async throws {
    let settings = try await Self.attachedSettings()
    try await settings.set(Settings.autoStartMethod, to: .unset)
    let onboarding = Self.beforeFinish()
    let session = Self.session(Calls(), settings: settings, onboarding: onboarding)

    await session.advance(gateIsOpen: { true }, unmetRequired: { [] })

    #expect(try await settings.get(Settings.autoStartMethod) == .loginItem)
  }

  @Test("A read with no server is said, in its own slot")
  func readProblems() async {
    let session = Self.session(
      Calls(), settings: SettingsModel(), onboarding: OnboardingModel(defaults: Self.defaults()))
    await session.mirrorPrivateAPIState()
    #expect(session.readProblem == ServerNotRunning().body)
  }

  @Test("The goals the server already implies are ticked once, and only once")
  func goalsSeededOnce() async {
    let calls = Calls()
    let onboarding = OnboardingModel(defaults: Self.defaults())
    let session = Self.session(calls, settings: SettingsModel(), onboarding: onboarding)

    // No server: nothing known, nothing ticked, and the seed waits.
    await session.seedGoalsFromServer()
    #expect(onboarding.selections.hasSeededGoalsFromServer != true)

    calls.existing = .init(pushDevices: 0, webhooks: 2, firebaseConfigured: false)
    await session.seedGoalsFromServer()
    #expect(onboarding.selections.goals.contains(.webhooks))
    #expect(onboarding.selections.hasSeededGoalsFromServer == true)

    onboarding.selections.goals = []
    await session.seedGoalsFromServer()
    #expect(onboarding.selections.goals.isEmpty, "seeded a second time over the person's answer")
  }

  // MARK: - The MCP server

  /// A fresh walk, standing on the goals step.
  private static func atGoals() -> OnboardingModel {
    let onboarding = OnboardingModel(defaults: defaults())
    while onboarding.current.id != .goals, !onboarding.isAtEnd { onboarding.advance() }
    return onboarding
  }

  @Test("Leaving the goals step with AI assistant ticked switches the MCP server on")
  func agentGoalSwitchesTheServiceOn() async {
    let calls = Calls()
    calls.mcpEnabled = false
    let onboarding = Self.atGoals()
    #expect(onboarding.current.id == .goals)
    let session = Self.session(calls, settings: SettingsModel(), onboarding: onboarding)
    onboarding.selections.goals = [.aiAgent]

    await session.advance(gateIsOpen: { true }, unmetRequired: { [] })

    #expect(calls.mcpWrites == [true])
    #expect(calls.mcpEnabled == true)
    #expect(session.enabledMCPThisWalk)
    #expect(onboarding.current.id != .goals)
    #expect(onboarding.plan.map(\.id).contains(.mcp))
  }

  @Test("Unticking AI assistant in the same walk switches it back off")
  func sameWalkSwitchesItBackOff() async {
    let calls = Calls()
    calls.mcpEnabled = false
    let onboarding = Self.atGoals()
    let session = Self.session(calls, settings: SettingsModel(), onboarding: onboarding)
    onboarding.selections.goals = [.aiAgent]
    await session.reconcileMCPService()

    onboarding.selections.goals = [.desktop]
    await session.reconcileMCPService()

    #expect(calls.mcpWrites == [true, false])
    #expect(calls.mcpEnabled == false)
    #expect(!session.enabledMCPThisWalk)
  }

  @Test("Setup never switches off an MCP server the person switched on themselves")
  func neverSwitchesOffWhatItDidNotSwitchOn() async {
    let calls = Calls()
    calls.mcpEnabled = true
    let onboarding = Self.atGoals()
    let session = Self.session(calls, settings: SettingsModel(), onboarding: onboarding)

    // Ticked over a service that is already on: nothing to do, and nothing owned.
    onboarding.selections.goals = [.aiAgent]
    await session.reconcileMCPService()
    #expect(!session.enabledMCPThisWalk)

    // Unticked, on a re-run for a phone: an unticked box is not a request to turn it off.
    onboarding.selections.goals = [.android]
    await session.reconcileMCPService()

    #expect(calls.mcpWrites.isEmpty)
    #expect(calls.mcpEnabled == true)
  }

  @Test("A refused switch leaves the walk owning nothing, so it switches nothing off later")
  func refusedWriteOwnsNothing() async {
    let calls = Calls()
    calls.mcpEnabled = false
    calls.acceptsMCPWrites = false
    let onboarding = Self.atGoals()
    let session = Self.session(calls, settings: SettingsModel(), onboarding: onboarding)
    onboarding.selections.goals = [.aiAgent]
    await session.reconcileMCPService()
    #expect(!session.enabledMCPThisWalk)

    // The person switches it on themselves, then unticks the goal.
    calls.mcpEnabled = true
    calls.acceptsMCPWrites = true
    onboarding.selections.goals = []
    await session.reconcileMCPService()

    #expect(calls.mcpWrites == [true], "switched off a service this walk never switched on")
    #expect(calls.mcpEnabled == true)
  }

  @Test("With no server there is no switch to read, and nothing is written")
  func noServerNoSwitch() async {
    let calls = Calls()
    let onboarding = Self.atGoals()
    let session = Self.session(calls, settings: SettingsModel(), onboarding: onboarding)
    onboarding.selections.goals = [.aiAgent]
    await session.reconcileMCPService()
    #expect(calls.mcpWrites.isEmpty)
    #expect(!session.enabledMCPThisWalk)
  }

  @Test("An existing access token ticks AI assistant on a later setup run")
  func accessTokenSeedsTheGoal() async {
    let calls = Calls()
    let onboarding = OnboardingModel(defaults: Self.defaults())
    let session = Self.session(calls, settings: SettingsModel(), onboarding: onboarding)
    calls.existing = .init(pushDevices: 0, webhooks: 0, firebaseConfigured: false, mcpClients: 1)
    await session.seedGoalsFromServer()
    #expect(onboarding.selections.goals == [.aiAgent])
  }

  @Test("The plan follows where the MCP endpoint is reachable from")
  func exposureIsMirrored() async throws {
    let settings = try await Self.attachedSettings()
    let onboarding = OnboardingModel(defaults: Self.defaults())
    onboarding.selections.goals = [.aiAgent]
    let session = Self.session(Calls(), settings: settings, onboarding: onboarding)
    let key = BuiltInManifests.mcp.storageKey(for: \MCPFields.exposure)

    // Unset is this Mac only.
    await session.mirrorMCPExposure()
    #expect(onboarding.selections.mcpReachesBeyondThisMac == false)
    #expect(!OnboardingRules.needsConnectionMethod(onboarding.selections))

    try await settings.set(MCPExposure.localNetwork.rawValue, forKey: key, isSecret: false)
    await session.mirrorMCPExposure()
    #expect(onboarding.selections.mcpReachesBeyondThisMac == true)
    #expect(OnboardingRules.needsConnectionMethod(onboarding.selections))

    try await settings.set(MCPExposure.thisMac.rawValue, forKey: key, isSecret: false)
    await session.mirrorMCPExposure()
    #expect(onboarding.selections.mcpReachesBeyondThisMac == false)
    #expect(session.readProblem == nil)
  }

  @Test("The MCP step mints one read-only token for the default lifetime, and keeps it")
  func stepMintsAReadOnlyToken() async throws {
    let calls = Calls()
    let registry = MCPClientRegistry(
      store: MCPClientStore(
        database: try AppDatabase.inMemory(contributors: [MCPClientSchema.self])))
    calls.mcpClients.attach(registry)
    let session = Self.session(
      calls, settings: SettingsModel(), onboarding: OnboardingModel(defaults: Self.defaults()))

    await session.mcpToken.create()
    let minted = try #require(session.mcpToken.minted)
    #expect(minted.client.grants == [.read])
    #expect(minted.client.allowedChats == nil)
    let lifetime = try #require(minted.client.expiresAt).timeIntervalSince(minted.client.createdAt)
    #expect(lifetime == 90 * 86_400)

    // Back and forward again: the same token, and no second row.
    await session.mcpToken.create()
    #expect(session.mcpToken.minted?.token == minted.token)
    #expect(try await registry.clients().count == 1)
    await calls.mcpClients.detach()
  }

  @Test("Concurrent advance calls while an earlier step awaits only move one step")
  func reentrantAdvanceIsIgnored() async {
    let gate = OnceContinuation<Void>()
    let onboarding = Self.atGoals()
    let startPosition = onboarding.position
    onboarding.selections.goals = [.aiAgent]

    let session = OnboardingSession(
      doors: .init(
        settingsModel: SettingsModel(),
        onboarding: onboarding,
        readMissingFields: {},
        recordPermissionSkip: { _ in },
        finishSetup: {},
        existingState: { nil },
        isMCPEnabled: { false },
        setMCPEnabled: { _ in try? await gate.value() },
        mintMCPToken: { _ in throw ServerNotRunning() }
      ))

    let first = Task { await session.advance(gateIsOpen: { true }, unmetRequired: { [] }) }
    await Task.yield()
    #expect(session.isAdvancing)
    // A second click/Return arriving while `setMCPEnabled` is suspended must be a no-op.
    await session.advance(gateIsOpen: { true }, unmetRequired: { [] })

    gate.resume(returning: ())
    await first.value

    #expect(!session.isAdvancing)
    #expect(onboarding.position == startPosition + 1)
  }
}
