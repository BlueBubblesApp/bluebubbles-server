//  AppModel
//  The root observable model. Owns the running server; the views read from it.
//
//  There is NO IPC here, and that is the point. View models call the same interfaces layer the
//  HTTP controllers call, in the same process. See `docs/agents/architecture.md`.

import BBAuth
import BBBuiltIns
import BBContacts
import BBCore
import BBDiagnostics
import BBEvents
import BBFaceTime
import BBInterfaces
import BBPrivateAPI
import BBServiceKit
import BBSettings
import BBShortcuts
import BBSystem
import BBTooling
import BBUpdates
import BlueBubblesAppCore
import BlueBubblesServerCore
import Foundation
import Observation
import SwiftUI

@Observable
@MainActor
final class AppModel {

  private(set) var phase: ServerPhase = .idle {
    didSet { reconcileMainWindow() }
  }

  /// What the current start is doing. Nil whenever the phase is not `.starting`.
  ///
  /// Read by `ServerStatusBar` and by Home. Cleared on every exit from `start`, success or
  /// failure, so a stale stage cannot outlive the attempt that set it.
  private(set) var startupStage: StartupStage?

  /// The running server, once every service is up. Nil throughout `start`.
  ///
  /// PRIVATE, and the facades are why: a view that could read this could read its context.
  /// What a view needs of the running server is a door on a facade (`ServerAccess.swift`) or
  /// a verb here (`finishSetup`, `restartService(_:)`).
  private var server: RunningServer?

  /// The composition a quit stops, from the moment its services begin to start rather than
  /// once they all have, and readable without the main actor; see `ShutdownTarget`.
  @ObservationIgnored let shutdownTarget = ShutdownTarget<RunningServer>()

  /// The concerns with their own state and lifetime. Each attaches in `start`, through
  /// `attachments`, which is also what detaches it; the views reach them as `model.alerts`
  /// etc.
  let permissions = PermissionsModel()
  let alerts = AlertsModel()
  let updates = UpdatesModel()
  let updater = SparkleUpdater()
  let integrations = IntegrationsModel()
  let onboarding = OnboardingModel()
  /// Export and import. A child model because both halves own work with a lifetime: an
  /// import unpacks into a temporary directory that has to be cleaned up whether or not
  /// the person goes through with it.
  let archive = ArchiveModel()
  let migration = MigrationModel()
  /// The log tail, followed while the Logs page is showing; see `LogsModel`.
  let logs = LogsModel()
  /// What the server is doing, sampled on the server and followed here; see `MetricsModel`.
  let metrics = MetricsModel()
  /// Each webhook's last delivery, and a version of the registered list; see `WebhooksModel`.
  let webhooks = WebhooksModel()
  /// Every managed program's status, and the buttons that act on them; see `ToolsModel`.
  let tools = ToolsModel()
  /// Each service's health, the Private API runtime's state and the client address; see
  /// `ServiceStateModel`.
  let serviceState = ServiceStateModel()
  /// Who is blocked, exempt or failing; see `AccessControlModel`.
  let accessControl = AccessControlModel()
  /// Counters for the device and audit tables, which their pages read themselves; see
  /// `TableVersionsModel`.
  let tableVersions = TableVersionsModel()
  /// MCP access tokens: a version of the list, and the door for minting and revoking one;
  /// see `MCPClientsModel`.
  let mcpClients = MCPClientsModel()

  /// Firebase setup state and its in-flight work.
  ///
  /// Owned here, not by `FirebaseView`. Guided provisioning takes minutes, and anything a
  /// view holds in `@State` (including the `Task` running the work) dies when the detail
  /// column shows another page. Held here, the run continues and the screen re-attaches to
  /// it with its progress intact; attached to the push capability once the server is up.
  let firebaseSetup = FirebaseSetupModel()

  /// What Home has read, and when. Owned here for the same reason `firebaseSetup` is: the
  /// reads are the most expensive the app makes, and held in the page's `@State` they ran
  /// again on every visit. See `HomeModel`.
  let home = HomeModel()

  /// What starting minimized has done to the main window; see `reconcileMainWindow`.
  @ObservationIgnored private let startMinimizedWindow: StartMinimizedWindow
  /// How a server is opened and built, and what a start does to the process and the Mac;
  /// see `ServerFactory.swift`. `live` in the app; a test hands in its own.
  @ObservationIgnored private let factory: ServerFactory
  @ObservationIgnored private let host: HostEffects
  /// The arguments this process was launched with.
  @ObservationIgnored private let launchOptions: LaunchOptions

  init(
    factory: ServerFactory = .live,
    launchOptions: LaunchOptions = .current,
    host: HostEffects = .live,
    startMinimizedWindow: StartMinimizedWindow = StartMinimizedWindow()
  ) {
    self.factory = factory
    self.launchOptions = launchOptions
    self.host = host
    self.startMinimizedWindow = startMinimizedWindow
    alerts.onUnreadCountChanged = { [weak self] in await self?.applyAppearance() }
    // A notification for each alert worth one, and its withdrawal with the alert's; see
    // `AlertNotification`.
    alerts.onRaised = { AlertNotification.post(for: $0) }
    alerts.onWithdrawn = { AlertNotification.withdraw($0) }
    integrations.onFailure = { [weak self] error, action in
      await self?.report(error, while: action)
    }
    onboarding.onPresentationChanged = { [weak self] in self?.reconcileMainWindow() }
    migration.onPresentationChanged = { [weak self] in self?.reconcileMainWindow() }
    serviceState.onHealthChanged = { [weak self] in self?.noteStartupProgress() }
  }

  // MARK: - Navigation state
  //
  // On the model rather than as `@State` in a view, because navigation is not only the
  // sidebar's business: an alert carries the remedy for its own problem, and "open the
  // Security tab" or "open this service's page" is one of the remedies. A page only the
  // user can reach by clicking cannot be offered. Every move goes through
  // `navigate(to:)`; the two slots a SwiftUI binding writes are the exception.

  /// Which sidebar page is showing. Moved only by `navigate(to:)`.
  private(set) var selection: Destination = .home {
    didSet {
      // The log tail is followed only while its page is showing; see `LogsModel`.
      guard selection != oldValue else { return }
      logs.setShowing(selection == .logs)
    }
  }

  /// What the Integrations page has pushed on top of itself. Settable because its
  /// `NavigationStack` writes it as the person goes Back.
  var detailPath: [ServiceIdentifier] = []

  /// Which tab of the settings page is showing. Moved only by `navigate(to:)`: the tabs are
  /// sidebar rows, and a row's press is a `Route`.
  private(set) var settingsTab: SettingsTab = .general

  /// Shows `route`. Both halves of a two-slot destination at once, so no caller can select
  /// the tab and leave the sidebar on another page.
  func navigate(to route: Route) {
    switch route {
    case .page(let destination):
      selection = destination
    case .settings(let tab):
      settingsTab = tab
      selection = .settings
    case .service(let id):
      let page = SidebarDestinations.page(
        for: id, connectionMethod: integrations.selectedConnectionMethod)
      if let page {
        selection = page
      } else {
        selection = .integrations
        detailPath = [id]
      }
    }
  }

  /// The running server's container. PRIVATE, and the facades are why.
  ///
  /// Handing a component the whole `AppContext` is an undeclared dependency: the type says
  /// "everything", so nothing states what the component actually needs. The HTTP controllers
  /// take narrow capabilities; the app is the OTHER consumer of that same layer and takes
  /// them the same way, through the facades this file builds (`security`, `messaging`,
  /// `delivery`, `subscription`, `monitoring`; see `ServerAccess.swift`). Nothing outside
  /// this file reads the context, so nothing builds a facade of its own or reaches past the
  /// doors they open; `FrontEndPlumbingPolicyTests` holds that for `server?.context` too.
  private var context: AppContext? { server?.context }

  var security: SecurityAccess { SecurityAccess(context: context) }
  var messaging: MessagingAccess { MessagingAccess(context: context) }
  var delivery: DeliveryAccess { DeliveryAccess(context: context) }
  var subscription: SubscriptionAccess { SubscriptionAccess(context: context) }
  var monitoring: MonitoringAccess { MonitoringAccess(context: context) }
  var connection: ConnectionAccess { ConnectionAccess(context: context) }

  // MARK: - Narrow access
  //
  // Two cross-cutting doors stay flat here because they have no natural group: `settings`,
  // read by most screens for unrelated reasons, and `serverAdmin`. Everything else is
  // grouped; see `ServerAccess.swift` for `security`, `messaging` and `delivery`.
  //
  // `serverAdmin` is nil whenever the server is not running, which is its normal state: the
  // app opens before the server starts, and screens are expected to render without one.
  // `settings` is a child model rather than an optional: with no server it THROWS
  // `ServerNotRunning` from every call, because a settings write that silently did nothing is
  // what an optional store produced at twenty-four call sites. See `SettingsModel`.

  /// The one door to the server's settings. Attached BEFORE the start delay, not after, so
  /// during a thirty-second delay the settings screen still opens and someone who set the
  /// delay too high can reach the row that sets it.
  let settings = SettingsModel()

  /// The admin API: server counts, and registering or removing a webhook. The same surface
  /// a client reaches over HTTP, which is why it is not under `delivery`: that group is the
  /// runtime side of getting an event out, and this is the configuration of one.
  var serverAdmin: AdminInterface? { context.map { AttachmentSources(context: $0).admin } }

  /// The app-level settings that take effect immediately.
  ///
  /// Watched here rather than by a service because no service owns them: they act on this
  /// process's Dock presence, which the server has no opinion about.
  static let appearanceKeys: Set<String> = [Settings.hideDockIcon.key, Settings.dockBadge.key]

  /// Follows `appearanceKeys`, for the life of the server. The one follow the model holds
  /// itself, because what it drives is the model's: the Dock.
  private let appearanceFollow = OwnedTask()

  // MARK: - Lifecycle

  /// The startup attempt in flight, owned HERE rather than by whatever triggered it.
  ///
  /// A start triggered from a view and awaited there is a dependent of that view: the
  /// headless launch closes the main window before the server is up, and anyone can close
  /// it during a start that takes minutes. See `beginStart`. Cleared on the main actor as the
  /// attempt returns, so a retry is accepted at once.
  private let startAttempt = SingleFlightTask()

  /// Starts the server on the model's own lifetime, and returns. The ONLY way to start it:
  /// the launch, every Start button, the migration wizard and `restart` all come here, and
  /// `start` is private so nothing can go round it.
  ///
  /// The caller says "start", not "start and stay alive until I have finished starting". A
  /// view cannot honor the second: it is torn down when its window closes, on the headless
  /// path deliberately and on every other path whenever the user closes the window during a
  /// startup that can legitimately take minutes on a large `chat.db`.
  ///
  /// Cleared when the attempt finishes, so a failed start can be retried; held while one is
  /// running, so a second press (or a window reopening) does not begin a second.
  /// `start()` guards on `phase` as well, but only once it is already running.
  func beginStart(_ origin: StartOrigin = .person) {
    startAttempt.runIfIdle { [weak self] in
      await self?.start(isUnattended: origin == .launchAgent)
    }
  }

  /// Who asked for a start. The launch agent starts the app at login or after a crash, with
  /// nobody watching; anything else, a person's copy handed over to the agent included, is a
  /// person.
  enum StartOrigin {
    case person
    case launchAgent
  }

  /// Waits for the start in flight, if any, to finish. For a test, which has to know when
  /// `beginStart` is done without sampling the phase it moves through.
  func settleStart() async { await startAttempt.wait() }

  /// The whole start, in three jobs: open storage and pass the migration gate, assemble the
  /// composition, bring its services up. Each is a function below.
  ///
  /// Private: every caller goes through `beginStart`, which holds the attempt on the model
  /// and refuses a second while one runs.
  ///
  /// - Parameter isUnattended: true when the launch agent started the app: at login, or after
  ///   a crash. Nobody is watching, which is what the startup delay and starting minimized are
  ///   both answers to. A person double-clicking the app, or pressing Start, is not this, and
  ///   neither is a person's copy handed over to the agent; see
  ///   `LaunchAgentContract.automaticLaunchArgument` and `AppBehaviorPolicy`.
  private func start(isUnattended: Bool) async {
    guard phase.canStart else { return }
    // Whatever the last attempt left attached. A start that stopped at the migration wizard
    // keeps onboarding, Home, the archive and the wizard attached to its storage for as long
    // as the wizard is up; this is where they let go of it, before another is opened.
    await attachments.detachAll()
    phase = .starting
    // Cleared on every exit below, so the stage cannot outlive the attempt that set it.
    defer { startupStage = nil }
    do {
      let options = launchOptions.compositionOptions
      guard let storage = try await openStorage(options: options) else { return }
      await decideStartMinimized(storage.settings, options: options, isUnattended: isUnattended)
      let built = try await assemble(storage: storage, options: options, isUnattended: isUnattended)
      try await bringUp(built)
    } catch {
      // Everything attached so far is detached, the composition (if one got as far as
      // existing) stopped, before the phase moves. A failure that leaves the composition
      // running is not just a leak: it holds `app.db`, and the user's next press of Start
      // then fails on a busy database rather than on whatever went wrong the first time.
      await attachments.detachAll()
      // The agent's copy meeting one already running: launchd starts the agent the moment it
      // is registered, and a person's copy registers it. Exiting 0 is what tells launchd to
      // leave it down; showing the failure would leave a second window up, and any other
      // status would have launchd start it again every thirty seconds.
      if error is SingleInstanceLock.AlreadyRunning, host.isAgentProcess() {
        host.exitProcess(EXIT_SUCCESS)
        return
      }
      // Kept in the UI rather than only logged. A server that failed to start is the
      // one moment the user most needs to be told why, and the log viewer is itself
      // part of the window that just failed to become useful.
      phase = .failed(DiagnosticText.sentence(for: error))
    }
  }

  /// Everything the current start has attached, each beside its own detach; see
  /// `ServerAttachments.swift`. The one list a stop, a failed start and the next start all
  /// undo.
  @ObservationIgnored let attachments = ServerAttachments()

  /// The first job: the instance lock, storage, what needs only storage, and the migration
  /// gate. Nil when the gate stopped the start and the wizard is showing; what was attached
  /// stays attached for it.
  ///
  /// Storage is opened HERE (after the lock, before anything is built) for three reasons.
  /// The lock means two copies cannot migrate at once. Nothing has been constructed, so
  /// there is no half-built server to tear down. And the same storage is handed to `build`
  /// afterwards rather than re-opened, because `SettingsStore` caches the whole table in
  /// memory and a second store would silently disagree with the first after either wrote.
  private func openStorage(
    options: ServerComposition.Options
  ) async throws -> ServerComposition.Storage? {
    startupStage = .checkingForAnotherCopy
    // Before anything is built. Two instances fight over the port AND the Private API
    // socket; see SingleInstanceLock. Inside the caller's `do` so the app surfaces it as a
    // normal startup failure with a readable reason, rather than crashing.
    try factory.acquireInstanceLock()

    startupStage = .openingStorage
    let storage = try await factory.prepareStorage(options)
    // Before the migration gate, so the wizard's Start Server path and an ordinary start
    // both see this server's walkthrough state rather than the Mac's.
    await attachments.attach(onboarding) { await $0.attach(storage.settings) }
    // Home's depth, from the same storage at the same moment: the page is showing before
    // the server is up, and should already be at the depth the person chose.
    await attachments.attach(home) { await $0.attach(storage.settings) }
    // Exporting a server that is blocked on the wizard is a reasonable thing to want, and
    // it needs no running services.
    await attachments.attach(archive) { $0.attach(storage: storage) }

    startupStage = .checkingForAnExistingInstall
    let status = await factory.migrationStatus(storage.settings)
    if let refusal = status.refusal {
      // Headless has no window to present a sheet from: `BlueBubblesApp` calls
      // `AppBehavior.closeMainWindow()` before this runs, so it takes the CLI's answer
      // instead: fail loudly, and say what to run. Silently starting on defaults is the
      // outcome this whole path exists to prevent.
      guard !options.headless else { throw refusal }
      await attachments.attach(migration) { $0.attach(storage: storage, status: status) }
      migration.present()
      phase = .migrationRequired
      return nil
    }
    return storage
  }

  /// Minimizes the window at the first moment the decision can be made truthfully.
  ///
  /// That moment is here, between the first job and the second. Storage is open, so the
  /// setting is known with its `--set` and config-file overrides applied. Onboarding has read
  /// its completion mark, and the migration gate has passed, which is why this cannot move
  /// earlier: an install the gate stops is about to present a sheet. It comes ahead of building
  /// the composition and ahead of the startup delay, because both are time spent with nobody
  /// watching, and `reconcileMainWindow` brings the window back if either goes wrong.
  private func decideStartMinimized(
    _ store: SettingsStore, options: ServerComposition.Options, isUnattended: Bool
  ) async {
    guard
      AppBehaviorPolicy.shouldStartMinimized(
        configured: await store.get(Settings.startMinimized),
        isUnattended: isUnattended,
        isHeadless: options.headless,
        isAwaitingSetup: !onboarding.isComplete || migration.isPresented
      )
    else { return }
    startMinimizedWindow.request(windowNeedsPerson: mainWindowNeedsPerson)
  }

  /// Whether the main window is showing something only a person can deal with.
  private var mainWindowNeedsPerson: Bool {
    AppBehaviorPolicy.mainWindowNeedsPerson(
      phase: phase,
      isMigrationPresented: migration.isPresented,
      isOnboardingPresented: onboarding.isPresented)
  }

  /// Brings the main window into line with what starting minimized owes it: minimizes a
  /// window that was waiting to be, or brings back one that now needs a person.
  ///
  /// Called from what can change the answer, rather than from a view: the phase, and the two
  /// setup sheets through `onPresentationChanged`. A view in a minimized window is the wrong
  /// place to find out that the window has to come back. The window's own `.task` calls it
  /// too, for a decision made before AppKit had shown the window.
  func reconcileMainWindow() {
    startMinimizedWindow.reconcile(windowNeedsPerson: mainWindowNeedsPerson)
  }

  /// The second job: build the composition, attach what has to exist before its services
  /// start, and honor the startup delay.
  private func assemble(
    storage: ServerComposition.Storage, options: ServerComposition.Options, isUnattended: Bool
  ) async throws -> RunningServer {
    startupStage = .assembling
    let built = try await factory.build(storage, options)
    let doors = AttachmentSources(context: built.context)
    // Before the delay, not after: during a 30-second startup delay the settings screen
    // should still open, so someone who set the delay too high can reach the row that sets
    // it.
    await attachments.attach(settings) { await $0.attach(doors.settings) }
    // Recorded AFTER settings so it runs BEFORE settings detaches, and from here every way
    // out (a stop, or a failure anywhere below) stops the composition. Without it a failed
    // start left the composition running and unreferenced, holding `app.db`, and the next
    // attempt failed on `SQLITE_BUSY` with an error that had nothing to do with the first.
    attachments.onDetach("server") { [weak self, shutdownTarget] in
      await built.stop()
      self?.server = nil
      shutdownTarget.release()
    }
    await attachments.attach(updates) {
      $0.attach(
        doors.settings, alerts: doors.alerts, announcer: doors.updateAnnouncer,
        transport: doors.http)
    }
    await attachments.attach(updater) {
      await $0.attach(
        doors.settings, alerts: doors.alerts, announcer: doors.updateAnnouncer)
    }
    // The "Updated to X" notice, in its own task: it is the one thing on this path that
    // is allowed to be late.
    Task { [updates] in await updates.noteVersionChange() }
    // Whether a scheduled relaunch may happen now: not while a scheduled message is
    // about to go out. A read that fails answers "not quiet", because a relaunch on top
    // of a schedule this could not see is the one outcome the check exists to prevent;
    // the install looks again in fifteen minutes.
    updater.isQuiet = { [weak self] in
      guard let schedule = self?.messaging.scheduling else { return true }
      guard let pending = try? await schedule.list(status: .pending) else { return false }
      return InstallWindow.isQuiet(scheduled: pending.map(\.scheduledFor), now: Date())
    }
    // Only when it can actually install. Left nil, the endpoint refuses and says no
    // updater is available, which is the truth for a local build.
    if updater.isAvailable {
      await doors.setUpdateInstaller(updater)
    }
    // Subscribes and seeds, BEFORE `start()`: the switched-off defaults the server seeds
    // while it comes up are writes to the same store, and arrive on the stream.
    await attachments.attach(integrations) { await $0.attach(doors.settings) }

    if let delay = AppBehaviorPolicy.startDelay(
      await doors.settings.get(Settings.startDelay), isUnattended: isUnattended
    ) {
      // The phase carries the countdown, so a stage underneath it would be a second,
      // contradictory answer to "what is happening": "Starting in 30s…" over "Reading the
      // Messages database…", which it has finished doing.
      startupStage = nil
      phase = .waiting(delay)
      try? await Task.sleep(for: delay)
      phase = .starting
    }
    return built
  }

  /// The third job: start the services, then attach and follow what reads a running server.
  private func bringUp(_ built: RunningServer) async throws {
    let context = built.context
    let doors = AttachmentSources(context: context)
    // BEFORE `start()`. The registry publishes a health snapshot on every service
    // transition, including the ones it makes while coming up, so following it here is
    // what turns the longest step of startup into visible progress rather than a spinner.
    // Following it early costs nothing: the stream is the same one, and the seed read
    // answers with every registered service. The runtime is followed from THIS composition,
    // because `server` is still nil for everything published during the start.
    await attachments.attach(serviceState) {
      $0.attach(
        health: built.registry, runtimes: doors.privateAPIRuntimes, settings: doors.settings)
    }
    startupStage = .startingServices(name: nil)
    // Through the shutdown target, so a quit that arrives while the services are coming up
    // waits for them and stops them, rather than finding no `server` and leaving them running.
    try await shutdownTarget.start(built) { try await $0.start() }
    server = built
    phase = .running
    await attachments.attach(permissions) {
      $0.attach(doors.permissions) { doors.hasMessageAccess }
    }
    await attachments.attach(alerts) { $0.attach(doors.alerts) }
    followAppearance(doors.settings)
    await attachments.attach(tools) { $0.attach(doors.tools, alerts: doors.alerts) }
    await attachments.attach(webhooks) { $0.attach(doors.webhooks, admin: doors.admin) }
    await attachments.attach(tableVersions) {
      $0.attach(devices: doors.pushDevices, audit: doors.auditEvents, contacts: doors.contacts)
    }
    await attachments.attach(accessControl) { $0.attach(doors.accessControl) }
    await attachments.attach(mcpClients) { $0.attach(doors.mcpClients) }
    await attachments.attach(metrics) { $0.attach(doors.metrics) }
    await attachments.attach(firebaseSetup) {
      $0.attach(push: delivery.push)
    }
    await attachments.attach(home) {
      $0.attach(
        reads: .live(
          admin: doors.admin,
          messaging: messaging,
          pushDevices: delivery.pushDevices,
          metrics: monitoring.metrics))
    }
    if let sink = built.logSink {
      let isShowing = selection == .logs
      await attachments.attach(logs) { $0.attach(sink, isShowing: isShowing) }
    }
    await applyStartupBehavior(doors.settings, alerts: doors.alerts)
    // Sparkle keeps its own daily schedule once it is running; a second timer would
    // check the same feed twice a day and could announce an update Sparkle is mid-way
    // through installing. The plain timer is for builds that cannot install.
    if !updater.isAvailable {
      updates.beginChecks()
    }
  }

  /// Names the service the registry has in flight, while the server is coming up.
  ///
  /// Only while `startupStage` is already on that step: the health follow runs for the whole
  /// life of the server, and a service restarting hours later because a setting changed is
  /// not the app starting. `ServiceHealth.starting` is the registry's own `startsInFlight`,
  /// so this reads a structural fact rather than a sentence; see `StartupStage`.
  private func noteStartupProgress() {
    guard case .startingServices = startupStage else { return }
    startupStage = .startingServices(
      name: serviceState.startingService.map(IntegrationCatalog.name(of:)))
  }

  /// The menu item. Sparkle's own windows when this build can install; otherwise the plain
  /// feed check, whose result `UpdatesModel.state` carries.
  func checkForUpdates() async {
    if updater.isAvailable {
      updater.checkForUpdates()
    } else {
      await updates.check(userInitiated: true)
    }
  }

  /// Follows the two appearance settings, so a change applies at once. Stopped by its entry
  /// on the attachment list; `applyStartupBehavior` applies them the first time.
  private func followAppearance(_ store: SettingsStore) {
    appearanceFollow.run { @MainActor [weak self] in
      for await change in await store.changes()
      where !change.changedKeys.isDisjoint(with: Self.appearanceKeys) {
        guard let model = self else { return }
        await model.applyAppearance()
      }
    }
    attachments.onDetach("appearance") { [appearanceFollow] in await appearanceFollow.stop() }
  }

  /// The settings that act on the app and the Mac, applied once the server is up.
  ///
  /// After start rather than before, because locking the screen is an "I am done here" gesture
  /// with nothing to undo it: performed before a start that then fails, it would hide the
  /// failure behind the lock screen. Minimizing is reversible, so it is decided far earlier
  /// (`decideStartMinimized`), and all that is left of it here is the last attempt for a
  /// window that never appeared in time.
  private func applyStartupBehavior(_ store: SettingsStore, alerts center: AlertCenter) async {
    await applyAppearance()

    startMinimizedWindow.settle(windowNeedsPerson: mainWindowNeedsPerson)

    if AppBehaviorPolicy.shouldOpenFindMy(
      enabled: await store.get(Settings.openFindMyOnStartup),
      cacheIsReadable: !FindMy.cacheIsEncrypted
    ) {
      host.openFindMy()
    }

    if AppBehaviorPolicy.shouldLock(
      enabled: await store.get(Settings.autoLockMac),
      uptime: host.systemUptime()
    ) {
      do {
        try await host.lockScreen()
      } catch {
        // Never fatal. Failing to lock is worth saying, and is not worth refusing to
        // run the server over.
        await center.raise(
          UserAlert(
            severity: .warning,
            title: "Could not lock the Mac",
            body: DiagnosticText.sentence(for: error),
            source: .appAlerts,
            dedupeKey: .lockScreenFailed
          )
        )
      }
    }
  }

  /// Dock icon and badge. Continuous: reapplied whenever either setting changes, and
  /// whenever the unread count moves.
  func applyAppearance() async {
    // Nothing to apply before there are settings to apply: `start` calls this once they
    // exist, and the unread count moving before then has no Dock policy to change.
    guard settings.isAvailable else { return }
    let hiddenBySetting: Bool
    let badgeEnabled: Bool
    do {
      hiddenBySetting = try await settings.get(Settings.hideDockIcon)
      badgeEnabled = try await settings.get(Settings.dockBadge)
    } catch {
      // `ServerNotRunning`, the only thing these reads throw: the server stopped between
      // the guard and the read, and the next start applies the appearance again.
      return
    }
    // A headless launch keeps the accessory policy whatever the setting says.
    //
    // `--headless` sets `.accessory` and closes the window at launch, so reapplying the
    // policy from `hide_dock_icon` alone (off by default) would leave a headless run with a
    // Dock icon and no window the moment startup finished: the one shape that cannot be
    // recovered from, since clicking the icon is how you would ask for a window back.
    let hidden = AppBehaviorPolicy.shouldHideDockIcon(
      isHeadless: launchOptions.isHeadless, hideDockIconSetting: hiddenBySetting)
    host.applyDock(hidden, alerts.unreadCount, badgeEnabled)
  }

  /// Detaches everything the start attached, the composition included.
  ///
  /// From `.migrationRequired` there is no server and nothing to stop: what the wizard holds
  /// stays attached until the next start releases it.
  func stop() async {
    guard server != nil else { return }
    phase = .stopping
    await attachments.detachAll()
    phase = .idle
  }

  func restart() async {
    await stop()
    beginStart()
  }

  /// What every Start button does, from whichever placement: the phase's
  /// `ServerPrimaryAction`, carried out. Nothing while a transition is under way, which the
  /// button also says by being disabled.
  func performPrimaryAction() async {
    guard !phase.isBusy else { return }
    switch phase.primaryAction {
    case .finishSetup: migration.present()
    case .stop: await stop()
    case .start: beginStart()
    }
  }

  /// Marks the app as on its way out, so the UI stops reading live service state.
  ///
  /// Quitting does NOT go through `stop()`. Every route out (⌘Q, the menu bar's Quit,
  /// `osascript`, a logout, a signal) reaches `applicationShouldTerminate`, which stops the
  /// SERVER directly and never touches the phase. So the phase stayed
  /// `.running` while every service shut down, and the sidebar went on interpreting their
  /// health as live: a connection method whose tunnel is closing on purpose renders as one
  /// that dropped, which is the opposite of what is happening.
  ///
  /// Only the phase. The shutdown itself is the delegate's, and it has a deadline this must
  /// not sit in front of.
  func beginShutdown() {
    guard phase != .idle else { return }
    phase = .stopping
  }

  /// Restarts one service, for an alert's `.retry` action and a service page's Try Again.
  ///
  /// The registry already supervises services with backoff; this is the manual override for
  /// when a user has fixed the underlying cause (plugged the network back in, restarted
  /// their tunnel) and does not want to wait out the next attempt.
  func restartService(_ service: ServiceIdentifier) async {
    guard let registry = server?.registry else { return }
    await registry.restart(service)
  }

  /// Setup has ended. Tells the running server, which raises the notice for a Contacts
  /// permission nobody answered; see `RunningServer.setupFinished`. Nothing with no server:
  /// the check at the next start covers it.
  func finishSetup() async {
    await server?.setupFinished()
  }

  // MARK: - Navigation

  /// The sidebar's rows. Every page but the Audit Log is always there; that one is shown
  /// while its feature is on and hidden while it is off or unknown (no server running).
  /// `SidebarDestinations` is the rule; this supplies the one fact it needs.
  var visibleDestinations: [Destination] {
    let enabled: Bool? =
      integrations.isAttached
      ? IntegrationCatalog.manifest(BuiltInManifests.ID.auditLog).map(integrations.isEnabled)
      : nil
    return SidebarDestinations.visible(auditLogEnabled: enabled)
  }

  /// Surfaces a failure the person caused and would otherwise never see: a settings
  /// write the store refused. A control that silently does nothing is the worst outcome:
  /// the toggle flips back on the next redraw and nothing says why.
  ///
  /// Through the alert center when the server is up, so it is persisted and badged like
  /// any other; before that, straight into the drawer.
  func report(_ error: any Error, while action: String) async {
    let alert = UserAlert(
      severity: .warning,
      title: "Could not \(action)",
      body: DiagnosticText.sentence(for: error),
      source: .appAlerts,
      dedupeKey: nil
    )
    await alerts.raise(alert)
  }

  /// Erases this installation's configuration and relaunches, so the next launch is a first
  /// launch; what is erased and what is kept is `InstallationReset`.
  ///
  /// The server stops first, so nothing writes to the database while it is removed. A reset
  /// that could not erase says so and starts the server again on what is still there.
  func resetInstallation() async {
    await stop()
    do {
      try await host.eraseInstallation()
    } catch {
      beginStart()
      await report(error, while: "reset BlueBubbles")
      return
    }
    await relaunch()
  }

  /// Relaunches the app.
  ///
  /// Full Disk Access does not take effect until the process restarts: the grant applies
  /// at open time, so "grant it and nothing happens" is the single most common way users
  /// get this wrong. The Permissions page offers this button once the grant is detected.
  ///
  /// The new copy is only opened, and this one only quits, once it is known to have
  /// worked: a relaunch that could not open anything says so and leaves the server running.
  func relaunch() async {
    switch RelaunchRoute.choose(isAgentProcess: host.isAgentProcess()) {
    case .handToLaunchd:
      // Not `AppTermination.quit()`: AppKit's termination ends the process with 0, which
      // launchd reads as a quit and leaves down. The services stop here instead, and the
      // status is what brings the new copy.
      await stop()
      host.exitProcess(LaunchAgentContract.restartExitCode)

    case .reopenAfterStopping:
      await stop()
      // Release the single-instance flock before spawning the replacement so it does not
      // fail with `AlreadyRunning` against this exiting copy. If opening fails, `beginStart()`
      // below re-acquires the lock.
      factory.releaseInstanceLock()
      // Through `HostEffects`, as every other effect on the process is, so the sequence runs
      // in a test (`RelaunchTests`) without opening a second app or quitting the test run.
      do {
        try await host.openNewInstance()
      } catch {
        beginStart()
        await report(error, while: "relaunch BlueBubbles")
        return
      }
      host.quit()
    }
  }
}
