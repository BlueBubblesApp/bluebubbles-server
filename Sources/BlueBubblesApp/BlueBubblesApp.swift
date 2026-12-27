//  BlueBubblesApp
//  The application entry point. See `docs/agents/architecture.md`.

import BBCore
import BBInterfaces
import BBSystem
import BlueBubblesAppCore
import BlueBubblesServerCore
import Logging
import SwiftUI

@main
struct BlueBubblesApp: App {

  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

  /// Owned by the delegate, NOT by this scene.
  ///
  /// `@State` here would tie the model to the app's scenes, and the thing that goes wrong
  /// then is not the model's lifetime but the STARTUP's: see `AppDelegate`, which is where
  /// the server is started from and why.
  private var model: AppModel { delegate.model }

  /// Headless is decided before any UI exists.
  ///
  /// An activation policy (`.accessory`; see `AppBehaviorPolicy.activationPolicy(dockHidden:)`)
  /// rather than "skip creating windows": an app that merely opens no window still has a Dock
  /// icon, still appears in the app switcher, and still activates. The activation policy is
  /// what actually makes it a background process.
  ///
  /// **This is not the same as running without a GUI session.** `App` goes through
  /// `NSApplicationMain`, which needs a connection to the WindowServer: measured, not
  /// assumed: launched detached from a login session this binary exits before it logs
  /// anything at all, while `bluebubbles-server` from the same bundle serves requests
  /// normally. So `--headless` here means "a login item with no Dock icon", and a genuine
  /// headless install (a launch daemon, a headless Mac, CI) uses the CLI beside it,
  /// which links no AppKit.
  ///
  /// That is why both products exist, and why the CLI ships INSIDE the bundle rather than
  /// being dropped once there was an app: it is covered by the same signature and the same
  /// notarization ticket.
  private static let launchOptions = LaunchOptions.current

  var body: some Scene {
    Window("BlueBubbles", id: RootView.windowID) {
      RootView(model: model)
        // Parks `openWindow` where `applicationShouldHandleReopen` can reach it; see
        // `MainWindowOpener`.
        .background(MainWindowOpenerInstaller())
        // The minimum height is set by the tallest sheet, not by the content: the
        // onboarding sheet is 640 points at its ideal size (`SheetSize.onboarding`), and a
        // sheet taller than its window draws its footer (Continue and Quit) off the
        // bottom, out of reach.
        .frame(minWidth: 900, minHeight: 700)
        .task {
          // The ONLY parts of launching that need a window: dismissing one, and minimizing
          // one when that was decided before it appeared.
          //
          // Everything else (the signal handlers, the activation policy, starting the
          // server) happens in `AppDelegate.applicationDidFinishLaunching`, because this
          // `.task` does not always run. It belongs to the window's content view, and the
          // window is not guaranteed to exist: AppKit opens no window at launch when argv
          // leaves a stray positional argument behind, which `--headless --set k=v` does
          // every time. See `AppDelegate` for the measurement.
          //
          // `.accessory` permits windows, so the main one is dismissed rather than left
          // on screen: headless means no window, not no menu bar.
          if Self.launchOptions.isHeadless {
            AppBehavior.closeMainWindow()
          }
          model.reconcileMainWindow()
        }
    }
    // Declared, as the reference window's is. Without it the first launch opens at whatever
    // SwiftUI derives from the content, which for a split view is close to the minimum.
    // Tall enough that the sidebar shows every Settings tab without scrolling.
    .defaultSize(width: 1120, height: 860)
    .windowToolbarStyle(.unified)
    .commands {
      CommandGroup(replacing: .newItem) {}
      // AppKit's own Quit calls `terminate` over an open sheet; see `AppTermination`.
      CommandGroup(replacing: .appTermination) {
        Button("Quit BlueBubbles") { AppTermination.quit() }
          .keyboardShortcut("q", modifiers: .command)
      }
      // ⌘, opens Settings, as it does in every Mac app with a Settings page. Replacing the
      // group rather than adding to it: there is no `Settings` scene, so the default item
      // would sit in the menu and do nothing.
      CommandGroup(replacing: .appSettings) {
        NavigationMenuItem(
          page: .settings, title: "Settings…", shortcut: KeyboardShortcut(","), model: model)
      }
      CommandGroup(after: .appInfo) {
        Button("Check for Updates…") {
          Task { await model.checkForUpdates() }
        }
        .disabled(!model.phase.isRunning)
        // The walkthrough, on demand: someone adding a phone months after setting up for
        // a desktop client gets the same guided path, with their earlier answers kept.
        Button("Setup Assistant…") { model.onboarding.present() }
          .disabled(!model.phase.isRunning)
      }
      // Replacing the group, not adding to it: with no help book in the bundle, the default
      // "BlueBubbles Help" item opens a dialog saying help is not available.
      CommandGroup(replacing: .help) {
        HelpMenuItems()
      }
      // ⌘1 to ⌘9 walk the sidebar in its own order, over the rows it is SHOWING: the Audit
      // Log row comes and goes with its feature, and a shortcut to a hidden page would open
      // a page the sidebar does not name. `SidebarDestinations.menuPages` is the rule.
      CommandMenu("Go") {
        ForEach(SidebarDestinations.menuPages(visible: model.visibleDestinations), id: \.page) {
          item in
          NavigationMenuItem(
            page: item.page, title: item.page.title,
            shortcut: item.digit.map { KeyboardShortcut(KeyEquivalent(Character(String($0)))) },
            model: model)
        }
      }
    }

    // The API reference, in its own window rather than a sidebar page or a sheet.
    //
    // It is a reference: the thing people do with it is keep it open beside something else
    // while they write a client. A sidebar destination would make that impossible without
    // losing their place in the app, and a sheet would make it modal over a server they
    // may well want to look at at the same time.
    //
    // `Window` and not `WindowGroup`: one reference, opened repeatedly, is one window.
    // A group would hand out a new copy on every click, each regenerating the document.
    Window("API Reference", id: APIDocsView.windowID) {
      APIDocsView(model: model)
        .frame(minWidth: 720, minHeight: 480)
    }
    .defaultSize(width: 1180, height: 820)

    // The server is a background service, so the menu bar is
    // where people actually interact with it day to day, and it is the ONLY indication
    // the server is running once the Dock icon is hidden, which is why the headless path
    // must not use an activation policy that suppresses it.
    MenuBarExtra {
      MenuBarContent(model: model)
    } label: {
      MenuBarIcon(isRunning: model.phase.isRunning)
        .accessibilityLabel(MenuBarIcon.name(isRunning: model.phase.isRunning))
    }
  }
}

/// The menu bar icon, named for VoiceOver.
///
/// Built from an `NSImage` because the status item reads its spoken name off the image's
/// own accessibility description: from `MenuBarExtra(_:systemImage:)` that is the symbol's,
/// so VoiceOver announced "Message", and an `.accessibilityLabel` on a SwiftUI `Image` does
/// not reach the status item (the caller sets one anyway, for SwiftUI's own tree). The state
/// is in the name because the picture says it only as filled against outlined.
private struct MenuBarIcon: View {

  let isRunning: Bool

  static func name(isRunning: Bool) -> String {
    isRunning ? "BlueBubbles, running" : "BlueBubbles, stopped"
  }

  var body: some View {
    let symbol = isRunning ? "message.fill" : "message"
    let name = Self.name(isRunning: isRunning)
    if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: name) {
      Image(nsImage: image)
    } else {
      Image(systemName: symbol)
    }
  }
}

/// The Help menu: the documentation and the community the toolbar's menu links to, and the
/// reference window.
///
/// Its own `View` because `openWindow` and `openURL` are environment values: read from the
/// `App` type they are empty, and the buttons silently do nothing.
private struct HelpMenuItems: View {

  @Environment(\.openWindow) private var openWindow
  @Environment(\.openURL) private var openURL

  var body: some View {
    ForEach(CommunityLink.all.filter { $0.id != "donate" }) { link in
      Button(link.title) { openURL(link.url) }
    }
    Divider()
    Button("API Reference") { openWindow(id: APIDocsView.windowID) }
  }
}

/// A menu item that shows one sidebar page.
///
/// Its own `View` for the same reason `HelpMenuItems` is: it opens the main window first,
/// so a shortcut pressed with the window closed brings the page up rather than changing a
/// selection nobody can see, and `openWindow` is only readable from a view.
private struct NavigationMenuItem: View {

  let page: Destination
  let title: String
  /// On the button itself rather than on this view, so the menu shows it.
  let shortcut: KeyboardShortcut?
  let model: AppModel

  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Button(title) {
      openWindow(id: RootView.windowID)
      model.navigate(to: .page(page))
    }
    .keyboardShortcut(shortcut)
  }
}

/// SIGTERM and SIGINT quit the app, the way the menu does.
///
/// Hummingbird's `runService()` defaults to claiming SIGTERM and SIGINT for its own graceful
/// shutdown, PROCESS-WIDE, which would let a `pkill`, a script, or `launchctl kill TERM`
/// shut the HTTP server down and leave the app running: alive, no listening socket, UI still
/// reporting "running". The listener declines those signals (see `HTTPListener`), which
/// leaves them for their actual owner, which is this.
///
/// A file-scope `let`, NOT a property on the delegate. `TerminationSignals` delivers only
/// while it is held, and `NSApplication.delegate` is a WEAK reference, so a handle parked on
/// a delegate has a lifetime nothing here controls, and the failure mode is silent, since the
/// signals stay ignored with nothing listening for them. A global `let` is initialized once,
/// on first use, and never released, which is what process-wide signal handling wants.
@MainActor
private let terminationSignals = TerminationSignals(queue: .main) { value in
  // Routed through `terminate` rather than exiting here, so a signal and a menu Quit take
  // exactly the same path, including the server shutdown in `applicationShouldTerminate`.
  //
  // The logger is built HERE rather than stored, and that is not a style choice: a `Logger`
  // resolves its handler when it is created, and this is created long before the server
  // bootstraps logging. A logger held as a property would write to stderr, which for an
  // app launched by LaunchServices means nowhere at all.
  Logger(label: "bluebubbles.app").info(
    "Received a termination signal; quitting",
    metadata: ["signal": .stringConvertible(value)]
  )
  // The queue IS the main queue, so this asserts that isolation rather than hopping to
  // it: a hop would put the terminate in a later turn of the run loop, which is the sort
  // of gap a second signal arrives in.
  MainActor.assumeIsolated { AppTermination.quitForSignal() }
}

/// Termination and reopen behavior, which `App` alone cannot express.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

  /// The root model, owned HERE.
  ///
  /// Not a `weak var` the scene assigns from the main window's `.task`: that makes the
  /// delegate's view of the app depend on a window having appeared, which is exactly the
  /// assumption `applicationDidFinishLaunching` below exists to stop making.
  let model = AppModel()

  /// What a click on one of the app's notifications does; see `NotificationResponder`.
  private lazy var notifications = NotificationResponder(model: model)

  /// Starts the server, from the one place that always runs.
  ///
  /// **A SwiftUI `Window` scene is not guaranteed to open, so its `.task` is not a safe place
  /// to launch from.** AppKit opens no window at all when argv still holds a positional
  /// argument after it has paired the `-key value` arguments into `NSArgumentDomain`: it
  /// reads the leftover as a file to open. `--headless --set k=v` produces one every time,
  /// because `--headless` takes no value, so AppKit pairs it with `--set` and `k=v` is left
  /// over. Measured on a live build: `--headless` alone starts normally, `--headless --set
  /// socket_port=15879` never runs the window's `.task` at all, and a bare `BlueBubbles
  /// hello` does the same. With startup living in that task, the result is a process that
  /// looks alive, serves nothing, and logs NOTHING, because the failure path only sets
  /// `phase` and headless has no window to show a phase in.
  ///
  /// This message does arrive at an `@NSApplicationDelegateAdaptor` object: verified by
  /// probe on macOS 26, alongside `applicationWillFinishLaunching` and
  /// `applicationShouldTerminate`.
  func applicationDidFinishLaunching(_ notification: Notification) {
    // Before `start`, so a signal arriving during a slow startup still finds something to
    // shut down. Touching this installs it; it is a global, so it happens exactly once.
    _ = terminationSignals
    // AppKit installs its own handler while launching, so this replaces it only here.
    AppTermination.installQuitHandler()
    // Before anything can post one, so no click arrives with nobody to answer it.
    notifications.install()

    if LaunchOptions.current.isHeadless {
      // `.accessory`, NOT `.prohibited`.
      //
      // `.prohibited` suppresses the Dock icon AND every other way the app can present
      // itself (including the menu bar) so a headless server would run with no indication
      // whatsoever that it is running: no Dock icon, no status item, nothing to click to
      // stop it. `.accessory` is what "no Dock icon" actually means, and it is the same
      // policy the `hide_dock_icon` setting uses (see AppBehavior.applyDockVisibility).
      NSApplication.shared.setActivationPolicy(
        AppBehaviorPolicy.activationPolicy(dockHidden: true)
      )
    }

    Task { await startOrHandOver() }
  }

  /// Gives a hand-opened copy to the launch agent, or starts the server here.
  ///
  /// launchd supervises only a process it started, so a copy a person opened, or the one an
  /// update relaunched, would run with nothing to bring it back after a crash. When the agent
  /// is registered and idle this copy leaves a marker saying a person is watching, asks
  /// launchd to start the agent, and exits before it has taken the single-instance lock; the
  /// agent's copy reads the marker and behaves as a person's. `LaunchAtLogin.shouldHandOver`
  /// is the decision, and every question launchd does not answer runs here instead.
  private func startOrHandOver() async {
    let options = LaunchOptions.current
    let isAgent = LaunchAgentContract.isAgentProcess()
    // The guard only spares a `launchctl` call when its answer could not change anything.
    if !isAgent, !options.hasCommandLineOptions,
      LaunchAtLogin.shouldHandOver(
        isAgentProcess: isAgent, hasCommandLineOptions: options.hasCommandLineOptions,
        agentJob: await LaunchAtLogin.launchdJob())
    {
      // Before the agent starts: since macOS 14 an app cannot take focus by itself, only be
      // given it by the active app, and this copy is the active one, the person having just
      // opened it. Without this the agent's copy comes up behind whatever was in front.
      NSApplication.shared.yieldActivation(
        toApplicationWithBundleIdentifier: LaunchAgentContract.mainBundleIdentifier)
      if await LaunchAtLogin.handOver() {
        // Nothing has started: no lock, no storage, no services. Exiting is the whole of it.
        exit(EXIT_SUCCESS)
      }
    }
    // After the hand-over, which already runs the installed copy when there is one, and
    // before anything starts, so a copy that moves leaves nothing behind.
    if await offerToMoveToApplications(isAgent: isAgent, options: options) {
      exit(EXIT_SUCCESS)
    }

    // Who opened the app, not "the app opened this rather than the button". The startup
    // delay and starting minimized both hide the window from somebody who may well be
    // watching it; see `LaunchAgentContract.automaticLaunchArgument`. A copy a person handed
    // over is the agent's process and theirs at once, and it is theirs that counts.
    let handedOver = isAgent && LaunchAgentContract.consumePersonHandover()
    // The copy before this one was asked to quit and was killed before it finished: a Force
    // Quit after a hung shutdown, or a crash in it. launchd restarted it because the exit was
    // a signal; the person asked for it to stop, so this one exits 0 and launchd leaves it
    // down. Consumed even when a person handed over, because their copy is the newer ask.
    if isAgent, LaunchAgentContract.consumeQuitRequest(), !handedOver {
      exit(EXIT_SUCCESS)
    }
    if handedOver {
      // launchd, not LaunchServices, started this copy, so nothing brings it forward but this:
      // it takes the focus the person's copy yielded before handing over.
      NSApplication.shared.activate()
    }
    model.beginStart(options.wasLaunchedAutomatically && !handedOver ? .launchAgent : .person)
  }

  /// Offers to move a copy running from a disk image or a translocated path to Applications.
  ///
  /// True when the copy in Applications was opened and this process should exit: it has taken
  /// no lock and opened no storage, so exiting is all there is to it. Every failure says why
  /// in a second alert and starts the server from here, which works for this launch.
  /// `MoveToApplicationsOffer` decides whether to ask and what it says; `ApplicationMover`
  /// does the copy.
  private func offerToMoveToApplications(isAgent: Bool, options: LaunchOptions) async -> Bool {
    guard let location = AppLocation.current else { return false }
    guard
      MoveToApplicationsOffer.shouldOffer(
        location: location, isAgentProcess: isAgent,
        hasCommandLineOptions: options.hasCommandLineOptions)
    else {
      Logger(label: "bluebubbles.app").warning(
        """
        Running from a disk image or a translocated path: launch at login and updates will \
        not work until BlueBubbles is in the Applications folder
        """,
        metadata: ["location": .string("\(location)")])
      return false
    }
    let mover = ApplicationMover(isRunning: { bundle in
      NSRunningApplication.runningApplications(
        withBundleIdentifier: LaunchAgentContract.mainBundleIdentifier
      ).contains { $0.bundleURL?.standardizedFileURL == bundle.standardizedFileURL }
    })
    let plan = mover.plan(source: Bundle.main.bundleURL)

    let offer = NSAlert()
    offer.messageText = MoveToApplicationsOffer.title
    offer.informativeText = MoveToApplicationsOffer.message(
      location: location, replacing: plan.replacing)
    offer.addButton(withTitle: MoveToApplicationsOffer.moveButton)
    offer.addButton(withTitle: MoveToApplicationsOffer.declineButton)
    NSApplication.shared.activate()
    guard offer.runModal() == .alertFirstButtonReturn else { return false }

    do {
      // On its own thread: the bundle is large, a copy from a compressed image is slow, and
      // one copy cannot stop halfway, so the cancellation check goes unread.
      let moved = try await onOwnThread { _ in try mover.move(plan) }
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.createsNewApplicationInstance = true
      _ = try await NSWorkspace.shared.openApplication(at: moved, configuration: configuration)
      return true
    } catch {
      let failure = NSAlert()
      failure.alertStyle = .warning
      failure.messageText = MoveToApplicationsOffer.failureTitle
      failure.informativeText = DiagnosticText.sentence(for: error)
      failure.runModal()
      return false
    }
  }

  /// Stops the server before the process goes away.
  ///
  /// Every quit except the menu bar's own button arrives HERE rather than at that button:
  /// ⌘Q, `osascript`, a logout, a signal. Without this they stop nothing, and what that
  /// costs is a tunnel that is never told to close, so the remote side holds a dead session
  /// open until it times out.
  ///
  /// `.terminateLater`, then the answer once the server has stopped. AppKit has a protocol
  /// for exactly this shape, and it is the only one that is safe here: parking the main
  /// thread on a semaphore until a detached `stop()` finished works only for as long as
  /// nothing in the stop path hops to the main actor, and the day something does, the thread
  /// holding the semaphore is the one that has to run it. The wait is bounded, because the
  /// process is about to exit either way and a wedged service must not hold a logout hostage.
  ///
  /// **The shutdown runs DETACHED and the reply goes back through the run loop, and the app
  /// deadlocks without both.** `.terminateLater` makes AppKit spin a NESTED run loop inside
  /// `-[NSApplication _shouldTerminate]` until the reply arrives, and that loop does not
  /// drain the main dispatch queue. A `Task {}` written here inherits this class's
  /// `@MainActor`, so it is enqueued exactly where nothing will pick it up: the shutdown
  /// never starts, the reply is never sent, and the nested loop waits forever. Not even the
  /// deadline below fires, because the task holding it never runs either.
  ///
  /// Measured on a live build with `sample`: the main thread parked under
  /// `_shouldTerminate → nextEventMatchingMask:`, and NO thread anywhere in `stop()`. It
  /// affected every route out of the app (the onboarding Quit button, ⌘Q, the menu-bar
  /// item, `SIGTERM`, and a logout) and presented as a Quit button that did nothing.
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // A state transition a support log wants by default, and the line that tells a quit
    // which did nothing apart from one which is still shutting down. Without it the two
    // are indistinguishable in a log: both are silence.
    Logger(label: "bluebubbles.app").info("Quit requested; stopping the server")

    // First, so a shutdown that hangs and is force-quit has already said that this was a
    // quit; `applicationWillTerminate` removes it once the shutdown has finished.
    if LaunchAgentContract.marksQuitRequest(
      isAgentProcess: LaunchAgentContract.isAgentProcess(),
      initiatedBySignal: AppTermination.initiatedBySignal)
    {
      LaunchAgentContract.markQuitRequested()
    }

    // Before the stop starts, so the window's last frames say "Stopping…" rather than
    // reporting each service's shutdown as though the server were still live. Also discard
    // any unpacked plaintext backup directory from an open archive inspection.
    model.archive.discardPending()
    model.beginShutdown()

    // The shutdown target, NOT `model.server`: that is nil until every service is up, so a
    // quit during a start would find nothing and leave what had started running. The target
    // holds the composition from the moment its services begin to start, and the stop below
    // waits for that start to settle first. See `ShutdownTarget`.
    let target = model.shutdownTarget
    guard target.isHolding else { return .terminateNow }

    // `Task.detached`, NOT `Task {}`: this must not be main-actor isolated. See above.
    // swiftlint:disable:next detached_task - the quit path's stop; see above
    Task.detached(priority: .userInitiated) {
      await Self.stopWithHardDeadline(target)
      // Whatever the deadline abandoned. The stop above is allowed to lose a race, and
      // when it does the daemon it was stopping would otherwise outlive this process
      // parented to launchd, still holding its tunnel. A start the deadline cut short is
      // the same case: what it had spawned so far is in the ledger.
      target.current?.terminateAbandonedDaemons()
      Self.replyToTerminate()
    }
    return .terminateLater
  }

  /// Waits for a start in flight to settle, then stops the server, or gives up after
  /// `shutdownDeadline`: whichever happens first. One deadline for both, because the wait is
  /// part of the shutdown a logout is held for.
  ///
  /// **A HARD bound, which `withTimeout` deliberately does not give.** Its task group cancels
  /// AND AWAITS the losing child on its way out, so an operation that does not observe
  /// cancellation is still waited for in full and the deadline only decides which error comes
  /// back. Everywhere else that is the right trade: nothing outlives the call. Here it is the
  /// wrong one: this deadline exists so that a wedged service cannot hold a logout hostage.
  ///
  /// With `withTimeout`, a quit while a connection method is in retry backoff runs well past
  /// the deadline and logs that it timed out only once the stop has finished anyway: a warning
  /// too late to mean anything, and a Quit button that looks dead meanwhile.
  ///
  /// The loser is left running, deliberately. The process is about to exit; a shutdown step
  /// that has not finished by now is one we are choosing to abandon rather than wait for.
  /// `abandoning(after:interruptible:operation:)` is that shape, shared with the CLI, which
  /// stops with the same deadline.
  private nonisolated static func stopWithHardDeadline(
    _ target: ShutdownTarget<RunningServer>
  ) async {
    let outcome = await abandoning(after: shutdownDeadline) {
      // Nil when a start in flight failed: it unwound itself, and there is nothing to stop.
      if let server = await target.settled() { await server.stop() }
    }
    guard outcome != .finished else { return }
    Logger(label: "bluebubbles.app").warning(
      "The server did not stop within \(shutdownDeadline.seconds)s; quitting anyway"
    )
  }

  /// Answers the `.terminateLater` above, from off the main thread.
  ///
  /// `DispatchQueue.main.async` would be wrong for the same reason `Task {}` is: the nested
  /// loop AppKit is blocking in does not service the main dispatch queue, so the reply would
  /// sit in the queue that is waiting for it.
  ///
  /// `CFRunLoopPerformBlock` schedules directly on the run loop, and every mode it
  /// has is named rather than `commonModes`: the whole problem is that the mode AppKit
  /// chose here is not one the common set drains. `CFRunLoopWakeUp` is required: the loop is
  /// asleep in `mach_msg` and a block alone does not rouse it.
  ///
  /// The block runs ON the main thread, which is what makes `assumeIsolated` true rather
  /// than hopeful: the run loop it is scheduled on is the main one.
  /// `nonisolated` on purpose: it is called from the detached shutdown, and requiring the
  /// main actor to deliver the reply would put it back in the queue that is waiting for it.
  private nonisolated static func replyToTerminate() {
    let runLoop = CFRunLoopGetMain()
    CFRunLoopPerformBlock(runLoop, CFRunLoopCopyAllModes(runLoop)) {
      MainActor.assumeIsolated {
        NSApplication.shared.reply(toApplicationShouldTerminate: true)
      }
    }
    CFRunLoopWakeUp(runLoop)
  }

  /// `RunningServer.shutdownDeadline`, the one the CLI also stops within.
  ///
  /// `nonisolated` because the detached shutdown reads it, and that task must not need the
  /// main actor, which is the whole point of it being detached.
  private nonisolated static let shutdownDeadline = RunningServer.shutdownDeadline

  /// The quit finished, so the exit is the 0 that launchd leaves down by itself and the
  /// marker `applicationShouldTerminate` wrote has nothing left to say. Left in place, it
  /// would refuse the next start launchd makes in this login, a `kickstart` included.
  func applicationWillTerminate(_ notification: Notification) {
    model.archive.discardPending()
    LaunchAgentContract.clearQuitRequest()
  }

  /// Closing the window must NOT quit: the server keeps running in the menu bar, which is
  /// the whole point of a background service. Quitting on last-window-close is the default
  /// and would stop the server every time someone tidied their desktop.
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    false
  }

  /// Clicking the Dock icon with no window open reopens the main window rather than doing
  /// nothing, which is what users expect and what the default does not do here.
  ///
  /// Not `activate(ignoringOtherApps:)` alone, which is precisely the default this replaces:
  /// it brings the app forward and opens no window. So after ⌘W, or after `--headless`
  /// closed the window at launch, clicking the Dock icon would do nothing at all — and
  /// clicking the icon is the only way back.
  ///
  /// `openWindow` is an environment value and a delegate cannot read one, which is why this
  /// goes through `MainWindowOpener`: a view that CAN read it parks the action there. If no
  /// window has ever been shown the action is absent, and activating is the honest fallback.
  func applicationShouldHandleReopen(
    _ sender: NSApplication,
    hasVisibleWindows flag: Bool
  ) -> Bool {
    if !flag {
      MainWindowOpener.open()
      NSApplication.shared.activate(ignoringOtherApps: true)
    }
    return true
  }
}

/// Carries SwiftUI's `openWindow` out to the AppKit delegate.
///
/// `@Environment(\.openWindow)` is readable only from a `View`, and
/// `applicationShouldHandleReopen` is on the delegate. The action is a value that stays valid
/// after its window closes, so a view stores it once and the delegate calls it later.
@MainActor
enum MainWindowOpener {

  private static var action: (@MainActor () -> Void)?

  static func install(_ openWindow: @escaping @MainActor () -> Void) {
    action = openWindow
  }

  /// Opens the main window, or does nothing when no view has ever installed an action:
  /// a launch that has never shown a window has nothing to reopen.
  static func open() { action?() }
}

/// Installs the opener. A zero-size view rather than a modifier on `RootView` so it runs
/// once with the scene and does not re-register on every redraw.
private struct MainWindowOpenerInstaller: View {

  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Color.clear
      .frame(width: 0, height: 0)
      .accessibilityHidden(true)
      .onAppear { MainWindowOpener.install { openWindow(id: RootView.windowID) } }
  }
}
