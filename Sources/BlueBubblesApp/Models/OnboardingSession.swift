//  OnboardingSession
//  What one showing of the setup walkthrough holds, and the sequence its Continue runs.
//
//  `OnboardingModel` is the plan: which steps, in what order, where the person is. This is
//  the rest of what the sheet holds while it is up (the typed password, the acknowledgments
//  a gate decides on, what each read of the server found) and the steps Continue takes: save
//  the password on the way out of the password step, read the connection method's missing
//  fields again and re-check the gate on the way out of the connection step, and on the last
//  step record a skipped permission and finish. Those sat on `OnboardingView` as `private func`s;
//  `OnboardingSessionTests` drives them.
//
//  Moving to the last step proposes Start at Login and the daily update check, each only
//  if it was never set: see `proposeKeepingTheServerUp()`.
//
//  Leaving the goals step is also where the MCP server is switched on for someone who
//  ticked "AI assistant", and switched back off if they untick it later in the same walk. The
//  session remembers whether it was the one that switched it on, because setup must never
//  switch off a service the person turned on themselves.
//
//  Owned by the sheet, not by `AppModel`: closing and reopening the walkthrough starts a new
//  session, which reads the stored password again rather than showing what was typed into a
//  sheet that was dismissed.

import BBAuth
import BBBuiltIns
import BBCore
import BBSettings
import BlueBubblesAppCore
import Observation

@MainActor
@Observable
final class OnboardingSession {

  /// What the session reaches beyond its own state, handed over so a test supplies them.
  struct Doors {
    /// The settings door; every write through it runs as the operator.
    let settingsModel: SettingsModel
    let onboarding: OnboardingModel
    /// Re-reads which required fields the chosen connection method still lacks.
    let readMissingFields: @MainActor () async -> Void
    /// Records that setup finished with these required permissions not granted.
    let recordPermissionSkip: @MainActor ([String]) -> Void
    /// Brings the server up as configured, now that setup is done.
    let finishSetup: @MainActor () async -> Void
    /// What the server already holds that implies a goal, or nil with no server.
    let existingState: @MainActor () async -> ExistingState?
    /// Whether the MCP service's switch is on, or nil when that cannot be said: no server,
    /// so no list of switches to read.
    let isMCPEnabled: @MainActor () -> Bool?
    /// Switches the MCP service on or off, as the operator.
    let setMCPEnabled: @MainActor (Bool) async -> Void
    /// Mints an MCP access token, as the operator.
    let mintMCPToken: @MainActor (MCPTokenDraft) async throws -> MCPClientRegistry.Minted
  }

  /// The counts `OnboardingRules.goalsImpliedByExistingState` decides from. A count that
  /// could not be read is nil, and counts as none: an unticked box is a question, and a
  /// wrong tick is an answer.
  struct ExistingState: Equatable {
    var pushDevices: Int?
    var webhooks: Int?
    var firebaseConfigured: Bool?
    var mcpClients: Int?
  }

  /// The reads the walkthrough makes of the server, each with its own failure slot. One
  /// slot for all of them was cleared by whichever read next succeeded, and showed a failure
  /// to read the Private API switch under the password field.
  enum Read: CaseIterable {
    case storedPassword
    case privateAPI
    case mcpExposure
    /// Reading whether Start at Login and the update check were ever set, and switching them
    /// on when they were not: `proposeKeepingTheServerUp()`.
    case keepRunning
  }

  private let doors: Doors
  private var onboarding: OnboardingModel { doors.onboarding }
  /// Prevents double-click / double-Return from running two concurrent `advance` calls that
  /// skip a required step while the first call is suspended on a settings write or read.
  private(set) var isAdvancing = false

  // Owned HERE rather than inside the password step, because Continue has to be able to
  // both refuse to advance on a bad password and persist a good one. While the step owned
  // them, it could only offer a Save button of its own, and skipping that button was exactly
  // how a server ended up with no password at all.
  var password = ""
  /// "Continue without", over a required permission that is not granted.
  var acknowledgedSkip = false
  /// "Set this up later", over a connection method whose program is not on this Mac. See
  /// `OnboardingRules.connectionGate`.
  var acknowledgedToolSkip = false

  /// Why Continue could not save the password. Shown on the card holding it, because it is
  /// about what is typed there.
  private(set) var saveError: String?
  /// Why a read the walkthrough makes could not be made, by which read.
  private(set) var readProblems: [Read: String] = [:]

  /// Whether the store ALREADY holds a password: a second run of setup, or an adopted
  /// Electron install whose password came across in the migration.
  ///
  /// Asked because the field cannot answer it. The stored password is deliberately never
  /// read back into the text field, so an empty field means "not set" on a fresh install and
  /// "set, and not shown" on every other, and treating the second as the first is what made a
  /// migrated server demand a new password on a step that then OVERWROTE the working one.
  /// Whether it exists is not a secret; its value is, and that is never materialized here:
  /// `SettingsModel.secret` answers with a `SecureString`, and only `isEmpty` is read.
  private(set) var hasStoredPassword = false

  /// Whether THIS walk switched the MCP service on. Only then may it switch it back off.
  private(set) var enabledMCPThisWalk = false

  /// The first access token, minted on the MCP step: read-only, for the default lifetime.
  /// Held here rather than by the step, so going Back and forward again shows the same
  /// token rather than a blank step over a token nobody can recover.
  let mcpToken: MCPTokenCreation

  init(doors: Doors) {
    self.doors = doors
    self.mcpToken = MCPTokenCreation(draft: .firstToken, mint: doors.mintMCPToken)
  }

  /// The first read that failed, in a fixed order, for the line above the buttons.
  var readProblem: String? {
    Read.allCases.lazy.compactMap { self.readProblems[$0] }.first
  }

  /// Why the typed password is unacceptable, or nil if it is fine. The SAME `PasswordPolicy`
  /// the settings write runs; see `OnboardingRules.passwordRejection`.
  var passwordRejection: String? {
    OnboardingRules.passwordRejection(typed: password, hasStoredPassword: hasStoredPassword)
  }

  // MARK: - Reading

  /// Whether a password is already stored. Re-read after a write, so the card stops offering
  /// to keep one the moment a new one has replaced it.
  func readStoredPassword() async {
    // `secret` returns nil when the Keychain could not be READ, which is not the same as
    // "there is none": answering false there would ask the person to set a new password over
    // one that exists and cannot be reached, and the write would land in the same Keychain
    // that just refused. Unreadable counts as present; the alert the store raises says so.
    //
    // NOT `presence(ofSecretKey:)`, which the settings screen uses to avoid materializing a secret.
    // Presence answers "is there a row", and this gate needs "is there a USABLE password": a
    // secret stored as the empty string is present and lets nobody in, and a setup step that
    // waved it through would finish with an open server.
    do {
      hasStoredPassword =
        try await doors.settingsModel.secret(Settings.password).map { !$0.isEmpty } ?? true
      readProblems[.storedPassword] = nil
    } catch {
      // No server, so nothing is known: the field is left asking, and the save Continue
      // attempts says the same thing in its own words.
      readProblems[.storedPassword] = DiagnosticText.sentence(for: error)
    }
  }

  /// Copies the Private API answer into the plan, so the group chat Shortcut step comes and
  /// goes with the switch.
  func mirrorPrivateAPIState() async {
    do {
      onboarding.selections.messagesPrivateAPI = try await doors.settingsModel.get(
        Settings.enablePrivateAPI)
      readProblems[.privateAPI] = nil
    } catch {
      readProblems[.privateAPI] = DiagnosticText.sentence(for: error)
    }
  }

  /// Ticks the goals the server's own state already implies, once.
  ///
  /// The walkthrough runs after a migration as well as on a blank install, and after one it
  /// is reviewing a server that already has a password, a connection method, devices and
  /// webhooks, so the goals step must not start from nothing. What may be
  /// inferred, and what deliberately may not, is `OnboardingRules.goalsImpliedByExistingState`.
  func seedGoalsFromServer() async {
    guard onboarding.selections.hasSeededGoalsFromServer != true else { return }
    guard let existing = await doors.existingState() else { return }
    onboarding.selections.goals.formUnion(
      OnboardingRules.goalsImpliedByExistingState(
        pushDevices: existing.pushDevices ?? 0, webhooks: existing.webhooks ?? 0,
        firebaseConfigured: existing.firebaseConfigured ?? false,
        mcpClients: existing.mcpClients ?? 0))
    onboarding.selections.hasSeededGoalsFromServer = true
  }

  /// Copies whether the MCP endpoint answers from beyond this Mac into the plan, so the
  /// connection step asks for a method exactly when an assistant somewhere else needs one.
  func mirrorMCPExposure() async {
    do {
      let key = BuiltInManifests.mcp.storageKey(for: \MCPFields.exposure)
      let exposure = MCPExposure(stored: try await doors.settingsModel.string(forKey: key))
      onboarding.selections.mcpReachesBeyondThisMac = exposure != .thisMac
      readProblems[.mcpExposure] = nil
    } catch {
      readProblems[.mcpExposure] = DiagnosticText.sentence(for: error)
    }
  }

  // MARK: - The MCP server

  /// Makes the MCP service's switch agree with the "AI assistant" goal, on the way out of the
  /// goals step.
  ///
  /// Ticked, the service is switched on if it is off, and this walk is recorded as the one
  /// that did it. Unticked, it is switched off ONLY when this walk switched it on: someone
  /// who enabled it themselves and is re-running setup for a phone has not asked for it to
  /// be turned off, and an unticked box is not that request.
  func reconcileMCPService() async {
    guard let isEnabled = doors.isMCPEnabled() else { return }
    let wantsAgent = onboarding.selections.goals.contains(.aiAgent)
    if wantsAgent, !isEnabled {
      await doors.setMCPEnabled(true)
      // Recorded only once the switch says so: a refused write must not leave this walk
      // believing it owns a service it never switched on.
      enabledMCPThisWalk = doors.isMCPEnabled() == true
    } else if !wantsAgent, isEnabled, enabledMCPThisWalk {
      await doors.setMCPEnabled(false)
      enabledMCPThisWalk = doors.isMCPEnabled() != false
    }
  }

  // MARK: - Moving on

  /// What Continue (or Finish) does.
  ///
  /// - Parameters:
  ///   - gateIsOpen: Asks the current step's gate, fresh. Re-checked at the moment of
  ///     leaving the connection step, not only from the last render: the service form inside
  ///     the step saves on focus loss, and the Continue click is what blurs it.
  ///   - unmetRequired: The required permissions still not granted, by id, for the record
  ///     the last step makes.
  func advance(
    gateIsOpen: @MainActor () -> Bool, unmetRequired: @MainActor () -> [String]
  ) async {
    guard !isAdvancing else { return }
    isAdvancing = true
    defer { isAdvancing = false }

    if onboarding.current.id == .goals {
      await reconcileMCPService()
    }
    if onboarding.current.id == .password {
      // Saved on the way out of the step rather than by a button inside it. A password that
      // was typed and not saved is indistinguishable, on every later screen, from one that
      // was never set.
      guard await savePassword() else { return }
    }
    if onboarding.current.id == .connection {
      await doors.readMissingFields()
      guard gateIsOpen() else { return }
    }

    guard !onboarding.isAtEnd else {
      // Recorded, so a later support conversation can establish that the person chose to
      // proceed without a required permission rather than never being asked.
      let unmet = unmetRequired()
      if !unmet.isEmpty { doors.recordPermissionSkip(unmet) }
      onboarding.complete()
      await doors.finishSetup()
      return
    }
    // Before the move, not after it: the last step's rows read their values as they
    // appear, and one drawn ahead of the write would show the switch off over a stored on.
    if onboarding.next?.id == .finish {
      await proposeKeepingTheServerUp()
    }
    onboarding.advance()
  }

  /// Switches Start at Login and the daily update check on, as setup's proposal, for a
  /// person who has never set either. Run on the way into the last step, whose Preferences
  /// rows show both: the proposal is made where it can be seen and turned off.
  ///
  /// Both are OFF as stored defaults, and stay so: a default applies to every start,
  /// including a headless run from a build folder that has no business registering a login
  /// item or reaching out for updates. Setup is a person, at this Mac, setting up a server
  /// meant to keep running, and for them off is the wrong answer: the first restart takes
  /// the server down until someone notices.
  ///
  /// Only a setting never written is proposed (`SettingSource.declaredDefault`, or Start at
  /// Login's legacy `unset`). One the
  /// person turned off, in Settings or on an earlier walk, is an answer, and a second walk
  /// through setup must not reverse it.
  func proposeKeepingTheServerUp() async {
    do {
      if try await startAtLoginWasNeverDecided() {
        try await doors.settingsModel.set(Settings.autoStartMethod, to: .loginItem)
      }
      if try await isUnset(Settings.checkForUpdates.erased) {
        try await doors.settingsModel.set(Settings.checkForUpdates, to: true)
      }
      readProblems[.keepRunning] = nil
    } catch {
      readProblems[.keepRunning] = DiagnosticText.sentence(for: error)
    }
  }

  /// `unset` is the Electron server's "never decided", carried across by the migration.
  private func startAtLoginWasNeverDecided() async throws -> Bool {
    if try await doors.settingsModel.get(Settings.autoStartMethod) == .unset { return true }
    return try await isUnset(Settings.autoStartMethod.erased)
  }

  private func isUnset(_ setting: AnySetting) async throws -> Bool {
    try await doors.settingsModel.source(setting) == .declaredDefault
  }

  /// Writes the password. Returns false if the store refused, leaving the step up.
  func savePassword() async -> Bool {
    do {
      // NOT written when the field is empty and one is already stored. Writing "" there
      // would clear a working password on the way past a step the person had no reason to
      // touch, and `PasswordPolicy` exempts the empty string (it is the shipped default) so
      // nothing below would have refused it.
      if !password.isEmpty {
        try await doors.settingsModel.set(Settings.password, to: password)
      }
      saveError = nil
      await readStoredPassword()
      return true
    } catch {
      // The store's own words. Its validator has a specific reason, more useful than
      // "invalid" and more useful still than the raw enum a generic catch renders.
      saveError = DiagnosticText.sentence(for: error)
      return false
    }
  }
}
