//  FirebaseSetupModel
//  The state of Firebase setup, held somewhere that outlives the screen showing it.
//
//  This exists because of a specific, reproducible failure: start the guided setup, click
//  away to another page, come back, and the screen is empty again, with no progress, no
//  spinner and no indication that Google is still creating a project. `FirebaseView` kept the
//  run in `@State` and launched it from a `Task` created inside a button action, so both the
//  state AND the task belonged to a view that SwiftUI tears down the moment the detail column
//  shows something else. The run was canceled halfway or orphaned entirely, and provisioning
//  takes MINUTES: a user is very likely to look at something else while it happens.
//
//  So the task is owned here, on a model that hangs off `AppModel` and lives as long as the
//  app does. Navigating away and back re-attaches to the same run, progress and all.
//
//  See `docs/EVENTS.md`.

import BBCore
import BBInterfaces
import BBPushKit
import BlueBubblesAppCore
import BlueBubblesServerCore
import Foundation
import Observation

@Observable
@MainActor
final class FirebaseSetupModel {

  /// What is happening right now. One enum rather than a set of Bools so two operations
  /// cannot both believe they are running, and so the UI can say WHICH one is busy.
  enum Activity: Equatable {
    case idle
    case signingIn
    case provisioning
    case importing
    case sendingTest
    case checkingRules
    case disconnecting

    var isBusy: Bool { self != .idle }

    var label: String? {
      switch self {
      case .idle: nil
      case .signingIn: "Waiting for Google sign-in…"
      case .provisioning: "Setting up your Firebase project…"
      case .importing: "Importing credentials…"
      case .sendingTest: "Sending a test notification…"
      case .checkingRules: "Checking security rules…"
      case .disconnecting: "Disconnecting…"
      }
    }
  }

  /// One line of the setup transcript.
  ///
  /// A live log table during provisioning is what makes a multi-minute operation legible. A bare
  /// progress bar cannot say that Google is still creating the database, or that the service
  /// account took four retries.
  struct Entry: Identifiable, Equatable {
    let id = UUID()
    let at: Date
    let text: String
    let isFailure: Bool
  }

  /// The result of the last thing the user asked for, and when it was said.
  ///
  /// An `ActionOutcome`, the app's one shape for what an action did, STAMPED rather than bare,
  /// for two reasons. An action whose honest answer is "nothing needed changing" (checking
  /// security rules that are already correct) otherwise produces no visible change at all:
  /// the spinner stops and the page looks identical, which is indistinguishable from the
  /// button not working. And repeating an action with the same outcome would rewrite the same
  /// text, so the second press also looks like nothing happened. A fresh identity each time
  /// fixes both. A step still in flight is `.waiting`: it is not finished, and Google is the
  /// one doing it.
  private(set) var status: PushStatus?
  private(set) var activity: Activity = .idle
  private(set) var progress: ProvisioningProgress?
  private(set) var transcript: [Entry] = []
  private(set) var outcome: StampedOutcome?
  /// Files from the last drop that were not credentials, each with its own reason. A drop
  /// of three files where one is wrong should say which one.
  private(set) var rejectedFiles: [CredentialInspection.RejectedFile] = []

  /// Set when an import would move the server to a different Firebase project. Holding it
  /// here rather than in the view means the confirmation survives navigation too, and the
  /// pending import is not lost if the user wanders off mid-question.
  private(set) var pendingProjectChange: CredentialInspection?

  /// Where a guided run is parked on a person's answer, and the Google sign-in it resumes
  /// with.
  ///
  /// A guided run stops three times to ask something, and each question needs the sign-in
  /// to carry on afterwards. The token travels INSIDE the question it is waiting on, so it
  /// lives exactly as long as the question does: answering, canceling or dismissing one
  /// replaces the case, and the token goes with it. A token held in a property of its own
  /// beside the question has to be cleared by hand on every path out, and a path that
  /// forgets keeps a Google credential in memory with no question left that could use it.
  enum GuidedSetupWait {
    /// The account's projects, offered after sign-in so setup can adopt one instead of
    /// creating another.
    case choosingProject([FirebaseProjectSummary], signIn: GoogleSignIn)
    /// The chosen project already has keys, so the user decides what happens to them
    /// before anything is minted or deleted.
    case decidingKey(KeyQuestion)
    /// Google will not create a Firestore database without a billing account. The project
    /// itself already exists at that point, so the recovery is to resume INTO it once
    /// billing is on, not to start again, which would create a second project and leave the
    /// first as an orphan.
    case awaitingBilling(projectId: String, signIn: GoogleSignIn)
  }

  /// The question a guided run is waiting on, if any. See `GuidedSetupWait`.
  private var waiting: GuidedSetupWait?

  /// The account's projects while the picker is up; empty otherwise.
  var projectChoices: [FirebaseProjectSummary] {
    guard case .choosingProject(let projects, _) = waiting else { return [] }
    return projects
  }

  var isChoosingProject: Bool {
    guard case .choosingProject = waiting else { return false }
    return true
  }

  /// The key question, while it is being asked.
  ///
  /// The dialog captures this when it builds its buttons and hands it back to
  /// `chooseKeyStrategy`, the shape `resolveProjectChange` uses and for the same reason:
  /// dismissing a `confirmationDialog` runs its binding's setter on the tap that runs the
  /// button, and that setter cancels. An answer that read the question back off the model
  /// could find it already gone.
  struct KeyQuestion {
    let plan: ProjectAdoptionPlan
    fileprivate let signIn: GoogleSignIn
  }

  var pendingKeyDecision: KeyQuestion? {
    guard case .decidingKey(let question) = waiting else { return nil }
    return question
  }

  /// The project waiting on a billing account.
  var pendingBillingProject: String? {
    guard case .awaitingBilling(let projectId, _) = waiting else { return nil }
    return projectId
  }

  /// Firebase provisioning on the running server. Nil with no server, which every operation
  /// answers by doing nothing; handed over once by `attach` rather than by each button, so
  /// an operation can only ever reach the server this model is attached to.
  @ObservationIgnored private var push: (any PushSetupProviding)?

  /// Attaches to the running server's push capability.
  func attach(push: (any PushSetupProviding)?) {
    self.push = push
  }

  /// Lets go of the server: the operation in flight is canceled and waited for, so it cannot
  /// keep a stopped server's context alive or land a result on the next one, and what this
  /// model showed about the server is cleared.
  ///
  /// The transcript stays: it is the record of what the person did, and the next visit to the
  /// page is where they read it.
  func detach() async {
    push = nil
    await operation.stop()
    status = nil
    activity = .idle
    progress = nil
    waiting = nil
    rejectedFiles = []
    pendingProjectChange = nil
  }

  /// The in-flight operation. Held so it is not tied to a view's lifetime, and so a second
  /// button press cannot start a concurrent run. Cleared on the main actor as the operation
  /// returns, so the next press is accepted at once.
  private let operation = SingleFlightTask()

  /// How many operations have begun running, counted as each body starts.
  ///
  /// Nothing on screen reads it. It is what makes the one-run-at-a-time rule in `start`
  /// observable: every operation's visible effect is idempotent (`report(rejected:)` assigns
  /// the list, `activity` ends `.idle`), so one run and two overlapping runs leave the same
  /// page, and only a count can tell them apart.
  @ObservationIgnored private(set) var runsStarted = 0

  /// Awaits whatever operation is running, if any.
  ///
  /// The model publishes its state in steps: `rejectedFiles` first, `activity` back to
  /// `.idle` a suspension later, so an observer that samples one of them has no way to know
  /// the operation is over. `.idle` cannot answer that on its own either, because it is also
  /// the state the model starts in. This is the one signal that means finished, and it is
  /// exact: `start` begins `operation` synchronously, so a caller that returns from
  /// `importFiles` and awaits this cannot miss it.
  ///
  /// Named for `EventBus.settle()`, which exists for the same reason.
  func settle() async { await operation.wait() }

  var isBusy: Bool { activity.isBusy }

  /// True while a provisioning run is going, including when nobody is looking at it.
  var isProvisioning: Bool { activity == .provisioning || activity == .signingIn }

  // MARK: - Status

  /// Refreshes the status shown on screen.
  ///
  /// Deliberately does NOT touch `activity`, `progress`, `transcript` or the messages: this
  /// runs from the view's `.task`, which fires every time the screen appears, and clearing
  /// them here would erase a running provisioning job's progress the instant the user
  /// navigated back to watch it: the exact bug this type exists to fix.
  func refresh() async {
    guard let push else { return }
    status = await push.pushInterface().status()
  }

  // MARK: - Guided setup

  /// Signs in and then asks which project to use.
  ///
  /// The choice comes BEFORE anything is created. Creating a project and offering the
  /// choice afterwards would leave an orphan behind every time somebody meant to adopt one.
  func beginGuidedSetup(openBrowser: @escaping @Sendable (URL) async -> Void) {
    start { [weak self] push in
      guard let model = self else { return }

      await model.set(activity: .signingIn)
      await model.note("Waiting for you to sign in to Google in your browser…")

      let signIn = GoogleSignIn(
        try await push.signIn(purpose: .firebase, openBrowser: openBrowser))

      await model.note("Signed in. Looking for existing Firebase projects…")
      let projects = try await push.listProjects(accessToken: signIn.accessToken)
      await model.offer(projects: projects, signIn: signIn)
    }
  }

  /// Continues with the user's choice. `nil` means "create a new project".
  func chooseProject(_ projectId: String?) {
    guard case .choosingProject(_, let signIn) = waiting else { return }
    waiting = nil

    start { [weak self] push in
      guard let model = self else { return }

      // A new project has no keys to reuse or delete, so there is nothing to ask.
      guard let projectId else {
        await model.runProvisioning(
          push: push, signIn: signIn, adopting: nil,
          strategy: .mintNew(deletingExisting: false))
        return
      }

      await model.set(activity: .provisioning)
      await model.note("Checking \(projectId)…")
      let plan = try await push.inspectProject(
        accessToken: signIn.accessToken, projectId: projectId)

      if plan.needsUserDecision {
        await model.askAboutKey(plan, signIn: signIn)
        return
      }
      await model.runProvisioning(
        push: push, signIn: signIn, adopting: projectId,
        strategy: .mintNew(deletingExisting: false)
      )
    }
  }

  /// Answers the Admin SDK key question, with the question the dialog captured.
  func chooseKeyStrategy(
    _ strategy: ServiceAccountKeyStrategy,
    for question: KeyQuestion
  ) {
    if case .decidingKey = waiting { waiting = nil }

    start { [weak self] push in
      guard let model = self else { return }
      await model.runProvisioning(
        push: push, signIn: question.signIn, adopting: question.plan.projectId,
        strategy: strategy
      )
    }
  }

  func cancelGuidedSetup() {
    waiting = nil
    activity = .idle
    report(.done("Setup canceled. Nothing was created or changed."))
  }

  /// The provisioning run itself, shared by every entry point above.
  private func runProvisioning(
    push: PushInterface,
    signIn: GoogleSignIn,
    adopting projectId: String?,
    strategy: ServiceAccountKeyStrategy
  ) async {
    set(activity: .provisioning)
    note(
      projectId == nil
        ? "Creating your Firebase project: this takes a few minutes."
        : "Configuring \(projectId!): this takes a moment.")

    do {
      let result = try await push.provision(
        accessToken: signIn.accessToken,
        adopting: projectId,
        keyStrategy: strategy
      ) { [weak self] step in
        await self?.record(step)
      }
      finish(
        status: result,
        message: "Firebase is set up. Project \(result.projectId ?? "configured")."
      )
      // The transcript's last line, not the banner's: the banner says what was set up, and a
      // "Setup finished." over it replaced the project's name with a sentence that says less.
      addToTranscript("Setup finished.")
    } catch {
      // Both of those types define `body { description }`, so this is the same string
      // they produced by hand, and a better one for anything else that reaches here.
      let text = DiagnosticText.sentence(for: error)
      report(.failed(text))
      transcript.append(Entry(at: Date(), text: text, isFailure: true))
      activity = .idle

      // Billing is the one failure here the user can fix and then carry straight on
      // from. The project, its APIs, its key and its app all exist already (only the
      // database is missing) so the sign-in is KEPT, in the question, and resuming adopts
      // the same project. Starting over would create a second project and abandon this one.
      if case ProvisioningError.billingRequired(let projectId) = error {
        waiting = .awaitingBilling(projectId: projectId, signIn: signIn)
      }
    }
  }

  /// The Google page where billing is enabled for the stalled project.
  var billingConsoleURL: URL? {
    pendingBillingProject.flatMap {
      URL(string: "https://console.cloud.google.com/billing/linkedaccount?project=\($0)")
    }
  }

  /// Carries on once the user says billing is enabled.
  ///
  /// Deliberately user-driven rather than a timed wait. The reference server sleeps for
  /// three minutes and retries once, which is a long time to stare at nothing if billing
  /// was enabled in twenty seconds, and not enough if the user went to find a card.
  func resumeAfterBilling() {
    guard case .awaitingBilling(let projectId, let signIn) = waiting else {
      // The token is the part that expires. Without it there is nothing to resume with,
      // and saying so beats a confusing failure a moment later.
      report(
        .failed(
          "That sign-in has expired. Start setup again and pick the same project: "
            + "everything already created will be reused."))
      return
    }
    waiting = nil

    start { [weak self] push in
      guard let model = self else { return }
      await model.note("Resuming setup for \(projectId)…")
      await model.runProvisioning(
        push: push, signIn: signIn, adopting: projectId,
        strategy: .mintNew(deletingExisting: false)
      )
    }
  }

  func dismissBillingPrompt() {
    guard case .awaitingBilling = waiting else { return }
    waiting = nil
  }

  // MARK: - Importing

  /// Inspects files and either imports them or raises the project-change question.
  func importFiles(_ urls: [URL]) {
    guard !urls.isEmpty else { return }
    start { [weak self] push in
      await self?.set(activity: .importing)
      let inspection = await push.inspect(urls)
      await self?.report(rejected: inspection.rejected)

      guard inspection.hasSomethingToImport else {
        // Every file was rejected. The per-file reasons are already on screen, so a
        // second generic error underneath them would just be noise.
        await self?.set(activity: .idle)
        return
      }

      // Asked BEFORE anything is written. Clearing every registered device is not a
      // consequence to discover afterwards.
      if inspection.projectChange != nil {
        await self?.ask(about: inspection)
        return
      }

      try await push.import(inspection)
      await self?.finishImport(push: push, inspection: inspection, clearedDevices: false)
    }
  }

  /// Answers the project-change confirmation.
  ///
  /// Takes the inspection as an ARGUMENT rather than reading `pendingProjectChange`, and
  /// that is load-bearing. A `confirmationDialog` binding's setter runs when the dialog
  /// dismisses, which happens on the same tap that triggers the button action, so a method
  /// that read the pending value would find it already cleared and silently import nothing.
  /// The view captures the inspection when it builds the buttons instead.
  func resolveProjectChange(
    _ inspection: CredentialInspection,
    clearDevices: Bool
  ) {
    pendingProjectChange = nil
    start { [weak self] push in
      await self?.set(activity: .importing)
      try await push.import(inspection, clearingDevices: clearDevices)
      await self?.finishImport(push: push, inspection: inspection, clearedDevices: clearDevices)
    }
  }

  /// Clears the pending question without importing.
  ///
  /// Called both by an explicit Cancel and by the dialog dismissing itself, so it says
  /// nothing about what happened: a message here would also land on top of the import that
  /// a "yes" just started.
  func dismissProjectChange() {
    guard pendingProjectChange != nil else { return }
    pendingProjectChange = nil
    if !isBusy { activity = .idle }
  }

  // MARK: - Managing a configured project

  func sendTest() {
    start { [weak self] push in
      await self?.set(activity: .sendingTest)
      let delivered = try await push.sendTestNotification()
      await self?.finish(
        status: nil,
        message: delivered > 0
          ? "Sent to \(delivered.counted("device"))."
          : "Nothing was delivered. The registered devices may no longer be reachable."
      )
    }
  }

  func repairRules() {
    start { [weak self] push in
      await self?.set(activity: .checkingRules)
      let result = try await push.repairSecurityRules()
      // Both outcomes are stated as something that HAPPENED ("rules are locked down"
      // describes a state and reads like the button did nothing) and the description
      // of the restart channel comes from the setting the check actually ran under.
      // A fixed sentence claiming the channel was "scoped" was printed whichever way
      // the switch was set, including right after it had been closed.
      let channel =
        result.remoteRestartEnabled
        ? "clients may write a restart request, which you have allowed"
        : "the restart channel is closed to clients"
      await self?.finish(
        status: nil,
        message: result.republished
          ? "Checked your Firebase security rules; they did not match your "
            + "settings and have been replaced. Your server's address is readable "
            + "by clients, writing it is denied, and \(channel)."
          : "Checked your Firebase security rules; your server's address is "
            + "readable by clients, writing it is denied, and \(channel). "
            + "Nothing needed changing."
      )
    }
  }

  func disconnect() {
    start { [weak self] push in
      await self?.set(activity: .disconnecting)
      try await push.disconnect()
      await self?.finish(
        status: await push.status(),
        message: "Disconnected. Your Firebase project was not changed."
      )
      await self?.clearTranscript()
    }
  }

  func setRemoteRestart(_ enabled: Bool) {
    start { [weak self] push in
      try await push.setRemoteRestartEnabled(enabled)
      await self?.finish(
        status: await push.status(),
        message: enabled
          ? "Remote restart is on. Clients can ask this server to restart."
          : "Remote restart is off. The Firebase command channel is no longer polled."
      )
    }
  }

  // MARK: - Running work

  /// Starts an operation, owning its task.
  ///
  /// One place holds the busy flag and the failure text, so no path can leave the screen
  /// stuck in a spinner. A run already in flight is left alone rather than canceled: the
  /// button that would start a second one is disabled, and a stray call must not kill a
  /// provisioning job halfway through creating a project.
  ///
  /// The refusal is checked HERE, before anything is touched, as well as by `runIfIdle`,
  /// which would refuse the second body on its own. What only this check prevents is the
  /// refused press clearing `outcome`: the banner belongs to the run in flight, and a press
  /// that starts nothing must change nothing.
  private func start(_ body: @escaping @Sendable (PushInterface) async throws -> Void) {
    guard let push, !operation.isRunning else { return }
    outcome = nil

    // Inherits the main actor, so the state updates inside are ordinary assignments and
    // the network work still suspends off it. `operation` clears as this closure returns,
    // on the main actor, so a second operation started immediately after is accepted, and a
    // late clear can never empty someone else's slot.
    operation.runIfIdle { [weak self] in
      self?.runsStarted += 1
      do {
        // Every operation here is one a person started from the Firebase page, and several
        // write settings (credentials, remote restart): recorded as theirs. See `asOperator`.
        try await asOperator { try await body(await Self.readyInterface(push)) }
        // Left alone when a step has parked the model deliberately: the
        // project-change question is "not busy, waiting for you", not "finished".
        if self?.pendingProjectChange == nil { self?.activity = .idle }
        self?.progress = nil
      } catch is CancellationError {
        self?.activity = .idle
        self?.progress = nil
      } catch {
        // `PushSetupError` and `ProvisioningError` both carry a sentence written for a
        // person, and both define `body { description }`, so the one rule reaches the
        // same string this chain spelled out, and a better one for anything else.
        let text = DiagnosticText.sentence(for: error)
        self?.report(.failed(text))
        self?.activity = .idle
        self?.progress = nil
        self?.transcript.append(Entry(at: Date(), text: text, isFailure: true))
      }
    }
  }

  /// A push interface with its service running, if it can be.
  ///
  /// Configured-but-not-running is a state the user can land in and cannot get out of: the
  /// gate reads the Keychain once, at startup, and swallows a read that FAILS as "there are
  /// no credentials", which is what a first launch does while the access dialog is still on
  /// screen. Push declines for the life of the process, the page reads the same credentials
  /// a moment later and reports the project as set up, and every button that needs the
  /// service answers "Push notifications are not running on this server".
  ///
  /// So the two are reconciled here, once per action, rather than left to the user to guess
  /// that restarting the server would fix it. Re-fetched afterwards because `PushInterface`
  /// captures the service it was built with: reloading through the one in hand would start
  /// the service and then act through a value that still holds nil.
  ///
  /// The condition mirrors the GATE, not this page's idea of "set up". Two different
  /// questions wear the name `isConfigured`: `PushStatus.isConfigured` means both files are
  /// present, while `PushDeliveryService.canRun` asks `PushCredentialStore.isConfigurable`,
  /// which is the service account ALONE. A server with a key and no `google-services.json`
  /// can send notifications: it is `hasServiceAccount` that decides whether a reload has
  /// any chance of starting push, and requiring both would leave exactly that server stuck.
  /// With no key at all, "not running" is correct and a reload would decline again.
  private static func readyInterface(_ push: any PushSetupProviding) async -> PushInterface {
    let interface = await push.pushInterface()
    guard !interface.isRunning, await interface.status().hasServiceAccount else {
      return interface
    }
    await interface.reload()
    return await push.pushInterface()
  }

  // MARK: - Mutations, from the run task

  private func set(activity: Activity) {
    self.activity = activity
  }

  private func record(_ step: ProvisioningProgress) {
    progress = step
    transcript.append(Entry(at: Date(), text: step.step.rawValue, isFailure: false))
  }

  /// A step of a run still in flight, in the transcript and on the banner.
  private func note(_ text: String) {
    addToTranscript(text)
    report(.waiting(text))
  }

  /// A line in the transcript only.
  private func addToTranscript(_ text: String) {
    transcript.append(Entry(at: Date(), text: text, isFailure: false))
  }

  /// Records what just happened, for the banner.
  private func report(_ outcome: ActionOutcome) {
    self.outcome = StampedOutcome(value: outcome, at: Date())
  }

  private func clearTranscript() {
    transcript.removeAll()
    progress = nil
  }

  private func report(rejected: [CredentialInspection.RejectedFile]) {
    rejectedFiles = rejected
  }

  private func ask(about inspection: CredentialInspection) {
    pendingProjectChange = inspection
    activity = .idle
  }

  private func offer(projects: [FirebaseProjectSummary], signIn: GoogleSignIn) {
    waiting = .choosingProject(projects, signIn: signIn)
    // Parked, not busy: the run is waiting on a person, and a spinner would say the
    // opposite.
    activity = .idle
    note(
      projects.isEmpty
        ? "No existing Firebase projects found on this account."
        : "Found \(projects.count.counted("existing project")).")
  }

  private func askAboutKey(_ plan: ProjectAdoptionPlan, signIn: GoogleSignIn) {
    waiting = .decidingKey(KeyQuestion(plan: plan, signIn: signIn))
    activity = .idle
  }

  private func finish(status: PushStatus?, message: String) {
    if let status { self.status = status }
    report(.done(message))
    self.activity = .idle
    self.progress = nil
  }

  /// Reports what an import actually achieved, including the half-configured case.
  ///
  /// "Credentials imported" is not enough. A service account with no `google-services.json`
  /// sends notifications but leaves `GET /api/v1/fcm/client` returning nothing, so clients
  /// cannot register in the first place, so that state must not be reported as complete
  /// success on this screen.
  private func finishImport(
    push: PushInterface,
    inspection: CredentialInspection,
    clearedDevices: Bool
  ) async {
    let status = await push.status()
    self.status = status
    self.activity = .idle

    var parts: [String] = []
    if inspection.serviceAccount != nil { parts.append("service account key") }
    if inspection.clientConfig != nil { parts.append("google-services.json") }
    var text = "Imported your \(parts.joined(separator: " and "))."

    if clearedDevices {
      text += " Registered devices were cleared; your clients will need to reconnect."
    }
    if !status.hasClientConfig {
      text +=
        " Still needed: the google-services.json. Without it clients cannot fetch "
        + "their Firebase configuration from this server and will not register for "
        + "notifications."
    } else if !status.hasServiceAccount {
      text +=
        " Still needed: the service account key. Without it this server cannot "
        + "send notifications or publish its address."
    }
    report(.done(text))
  }
}

/// A Google OAuth access token, held between the steps of a guided Firebase run.
///
/// Its own type rather than a `String` so it cannot be printed by accident: interpolated,
/// logged or dumped it reads as bullets, and the token itself is reachable only in this file,
/// where it is handed to the Google calls that need it. Held only inside
/// `FirebaseSetupModel.GuidedSetupWait`, so it lives as long as the question it is waiting on.
struct GoogleSignIn: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  fileprivate let accessToken: String

  init(_ accessToken: String) { self.accessToken = accessToken }

  var description: String { "GoogleSignIn(••••)" }
  var debugDescription: String { description }
  /// No children, so `dump` and a debugger's summary show the bullets too.
  var customMirror: Mirror { Mirror(self, children: []) }
}
