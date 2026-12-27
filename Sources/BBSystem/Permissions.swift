//  Permissions
//  macOS permissions as declared descriptors, checked authoritatively.
//
//  A permission that was not granted up front becomes a mysterious failure much later.
//  Three things stop that here:
//
//    1. **The probes are authoritative.** Reading a preferences plist and string-matching
//       the output says nothing about Full Disk Access; the authoritative check is to open
//       `chat.db`: if it opens, we have the access; if it does not, we do not.
//    2. **Checks are continuous.** Flipping a toggle in System Settings has to update the
//       app, or a user who grants a permission still sees it as missing and concludes it
//       did not work.
//    3. **Services gate on them.** A service whose permission is missing must not start
//       and fail obscurely at first use. `ServiceRegistry` refuses to start it and says why,
//       and `PermissionsMonitorService` tells it when the grant arrives.
//
//  **Accessibility is deliberately absent.** Nothing here drives another application's UI,
//  so there is no reason to ask for it: one fewer alarming permission in onboarding.
//
//  See `docs/AUTH.md`.

import AppKit
import BBCore
import BBPersistence
import BBServiceKit
import Contacts
import Foundation
import Logging
import UserNotifications

package enum PermissionStatus: String, Sendable, Equatable, Codable {
  case granted
  case denied
  /// Never asked. Distinct from `denied`, because one is worth prompting for and the other
  /// needs the user to go to System Settings: advice that is wrong for the other case.
  case notDetermined
  /// Blocked by policy: MDM, parental controls. No prompt will help.
  case restricted
  /// The check could not run. Reported rather than guessed at.
  case unknown

  /// Whether this status is the system actually saying no.
  ///
  /// `.unknown` is deliberately excluded: it means the check could not run, not that
  /// anything was taken away. Anything that alerts a user, or tells them a feature has
  /// stopped working, must ask this rather than `!= .granted`.
  package var isDefiniteRefusal: Bool {
    switch self {
    case .denied, .restricted, .notDetermined: true
    case .granted, .unknown: false
    }
  }
}

/// How one permission is checked.
///
/// Carried by every catalog entry (`PermissionsService.Declaration`, which cannot be built
/// without one), so a permission cannot be declared without saying how to check it. With the
/// checks a `switch` over identifiers beside the catalog, an entry added without a case
/// there reports `.unknown` for ever; when it is `.required`, the registry then refuses to
/// start the service that declared it, with a reason that reads as genuine. A new kind of
/// check is a new case here, and `PermissionsService.check(_:)` does not compile until it is
/// handled.
package enum PermissionProbe: Sendable, Equatable {
  case fullDiskAccess
  /// Apple Events to the app with this bundle identifier.
  case automation(bundleIdentifier: String)
  case contacts
  case notifications
  /// Not a grant but a boot configuration, read from the system.
  case systemIntegrityProtection
}

package struct Permission: Sendable, Identifiable {
  package let id: PermissionID
  package let title: String
  /// One user-facing sentence, always shown. A permission request without a reason is a
  /// permission users deny.
  package let why: String
  package let requirement: PermissionRequirement
  /// Deep link to the exact pane, not "open System Settings and find it".
  package let settingsPane: URL?
  /// Full Disk Access needs the app added by hand, and macOS may not apply it to a process
  /// already running. Both are stated. A grant the probe can see needs no relaunch at all, so
  /// this says to offer one, never that one is the only way.
  package let requiresRelaunch: Bool
  /// Whether the app can prompt, or the user must go to System Settings themselves.
  package let canPrompt: Bool

  package init(
    id: PermissionID,
    title: String,
    why: String,
    requirement: PermissionRequirement,
    settingsPane: URL? = nil,
    requiresRelaunch: Bool = false,
    canPrompt: Bool = false
  ) {
    self.id = id
    self.title = title
    self.why = why
    self.requirement = requirement
    self.settingsPane = settingsPane
    self.requiresRelaunch = requiresRelaunch
    self.canPrompt = canPrompt
  }
}

package struct PermissionState: Sendable, Equatable {
  package let id: PermissionID
  package let status: PermissionStatus
  package let checkedAt: Date

  package init(id: PermissionID, status: PermissionStatus, checkedAt: Date = Date()) {
    self.id = id
    self.status = status
    self.checkedAt = checkedAt
  }
}

// MARK: - Deep links

package enum SettingsPane {

  /// Pane identifiers changed in Ventura, which is below our macOS 14 floor, so one set of
  /// URLs covers every supported release and no version branching is needed.
  static func url(_ anchor: String) -> URL? {
    URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
  }

  package static let fullDiskAccess = url("Privacy_AllFiles")
  package static let automation = url("Privacy_Automation")
  package static let contacts = url("Privacy_Contacts")
  package static let notifications = URL(
    string: "x-apple.systempreferences:com.apple.preference.notifications")
}

// MARK: - Probes

/// The actual checks, behind a protocol so the service can be tested without the real system
/// state, which on a CI machine is neither granted nor deniable.
package protocol PermissionProbing: Sendable {
  func fullDiskAccess() async -> PermissionStatus
  func automation(bundleIdentifier: String) async -> PermissionStatus
  func contacts() async -> PermissionStatus
  func notifications() async -> PermissionStatus
  /// Nil when it could not be read.
  func systemIntegrityConfiguration() async -> SIPConfiguration?

  /// Prompts, where prompting is possible. Returns nil when there is nothing to ask:
  /// Full Disk Access and SIP have no dialog, so the caller re-reads the real status
  /// rather than being handed an invented one.
  func requestAccess(to id: PermissionID, bundleIdentifier: String) async -> PermissionStatus?
}

extension PermissionProbing {
  /// Default for probes that only observe, which is every test double.
  package func requestAccess(to id: PermissionID, bundleIdentifier: String) async
    -> PermissionStatus?
  {
    nil
  }
}

package struct SystemPermissionProbe: PermissionProbing {

  private let chatDatabasePath: String

  package init(
    chatDatabasePath: String = ChatDatabaseLocation.defaultPath
  ) {
    self.chatDatabasePath = chatDatabasePath
  }

  /// Authoritative: open the file we actually need.
  ///
  /// `FileManager.isReadableFile` is not enough: it consults the filesystem permission
  /// bits, which say yes even when TCC will refuse the open. Only opening it settles the
  /// question, and it is exactly the operation the server performs anyway.
  package func fullDiskAccess() async -> PermissionStatus {
    guard FileManager.default.fileExists(atPath: chatDatabasePath) else {
      // No Messages database at all. Not a permission problem, and reporting it as one
      // would send the user to the wrong settings pane.
      return .unknown
    }
    do {
      let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: chatDatabasePath))
      defer { try? handle.close() }
      // Read a byte: opening can succeed lazily on some paths.
      _ = try handle.read(upToCount: 1)
      return .granted
    } catch {
      return .denied
    }
  }

  /// A real tri-state.
  ///
  /// `askUserIfNeeded: false` matters: passing true would show a consent dialog as a side
  /// effect of *checking*, which is how a status page ends up prompting the user every time
  /// they look at it.
  /// **OFF THE COOPERATIVE POOL, AND BOUNDED.** Both halves are load-bearing.
  ///
  /// `AEDeterminePermissionToAutomateTarget` is a synchronous C call that makes an XPC
  /// round trip to `tccd`. Calling it directly from an `async` function blocks a thread the
  /// Swift concurrency runtime owns and expects back, and the runtime has only as many of
  /// those as the machine has cores. When `tccd` does not answer, startup would reach this
  /// point and stop: the HTTP listener bound (NIO runs its own threads) while every async
  /// task behind it starves, so the port accepts connections that are never served. From
  /// the outside that looks like a hung server with no error anywhere.
  ///
  /// `tccd` fails to answer for reasons that have nothing to do with this app. It stalls
  /// most readily for a process it cannot attribute to a bundle: an unbundled `swift run`
  /// binary is attributed to the terminal that spawned it, which is precisely the
  /// development configuration.
  ///
  /// So: run it on a thread that is ours to block, and give up after `deadline`. An
  /// unanswered probe is `.unknown`, which is what the type is for.
  package func automation(bundleIdentifier: String) async -> PermissionStatus {
    // Through the gate, which is what stops a stalled `tccd` costing a thread per call.
    // See `StalledProbeGate`.
    guard await Self.probeGate.beginProbe(bundleIdentifier) else { return .unknown }
    let status = await Self.boundedSyncProbe(
      deadline: Self.tccProbeDeadline,
      onAbandon: { await Self.probeGate.markStalled(bundleIdentifier) },
      onLateAnswer: { await Self.probeGate.clearStalled(bundleIdentifier) },
      probe: { Self.automationConsent(bundleIdentifier, askUserIfNeeded: false) })
    await Self.probeGate.endProbe(bundleIdentifier)
    return status
  }

  /// The Apple Events consent check itself: synchronous, and BLOCKING.
  ///
  /// It is an XPC round trip to `tccd`, and with `askUserIfNeeded` it also waits for a
  /// person to answer the consent dialog. So it is never called from async code directly:
  /// both callers hand it to `boundedSyncProbe`, which runs it on a thread of its own.
  /// `BlockingCallPolicyTests` holds both halves: this is the only call to
  /// `AEDeterminePermissionToAutomateTarget`, and nothing calls this outside a
  /// `boundedSyncProbe`.
  static func automationConsent(
    _ bundleIdentifier: String, askUserIfNeeded: Bool
  ) -> PermissionStatus {
    var target = AEAddressDesc()
    let created = bundleIdentifier.withCString { pointer -> OSErr in
      AECreateDesc(typeApplicationBundleID, pointer, strlen(pointer), &target)
    }
    guard created == noErr else { return .unknown }
    defer { AEDisposeDesc(&target) }

    switch AEDeterminePermissionToAutomateTarget(
      &target, typeWildCard, typeWildCard, askUserIfNeeded)
    {
    case noErr: return .granted
    case OSStatus(errAEEventNotPermitted): return .denied
    case OSStatus(errAEEventWouldRequireUserConsent): return .notDetermined
    // Messages is not running: macOS answers this only for a target that is.
    case OSStatus(procNotFound): return .unknown
    default: return .unknown
    }
  }

  /// How long a consent dialog is waited on before the request answers with whatever the
  /// probe says then. A person reading the dialog takes seconds, not this; the bound is for
  /// a dialog nobody is in front of, so the caller is not held for the life of the server.
  /// The dialog itself stays up, and an answer given after this lands in TCC as usual.
  static let consentPromptDeadline = Duration.seconds(120)

  /// Long enough that a busy but working `tccd` still answers, short enough that a wedged
  /// one does not hold up a server start.
  static let tccProbeDeadline = Duration.seconds(5)

  /// Runs a blocking probe on a dedicated thread, answering `.unknown` if it overruns.
  ///
  /// The thread is deliberately abandoned rather than canceled on timeout: a blocked
  /// `mach_msg` cannot be interrupted, and pretending otherwise would swap one hang for a
  /// crash. It is one thread, it ends when `tccd` finally replies, and nothing waits on it.
  ///
  /// **The deadline and the probe race for ONE continuation, and that shape is the fix.**
  /// This was a `withTaskGroup` with the probe in one child and the sleep in the other,
  /// taking whichever finished first. It read as bounded and was not: `withCheckedContinuation`
  /// ignores cancellation, so the probe child stayed blocked, and a task group AWAITS ITS
  /// REMAINING CHILDREN before it returns. `cancelAll()` bought nothing and the whole call
  /// still took as long as `tccd` did. The failure it exists to prevent, a server whose port
  /// is bound while every async task behind it starves, was therefore still live, and the
  /// comment claiming nothing waits on the thread was the reason nobody looked again.
  ///
  /// `Timeout.withTimeout` is not the tool here, for the reason its own header gives: this
  /// has to ANSWER rather than throw, because an unanswered permission probe is a real
  /// state (`.unknown`) rather than an error.
  /// - Parameter onAbandon: called when the deadline wins: a thread has been left
  ///   blocked. Called at most once.
  /// - Parameter onLateAnswer: called if that abandoned thread ever does return. Called at
  ///   most once, and only when `onAbandon` already fired.
  static func boundedSyncProbe(
    deadline: Duration,
    onAbandon: (@Sendable () async -> Void)? = nil,
    onLateAnswer: (@Sendable () async -> Void)? = nil,
    probe: @escaping @Sendable () -> PermissionStatus
  ) async -> PermissionStatus {
    let abandoned = Locked(false)
    // Resolved by whichever of the thread and the deadline answers first; the other's
    // `resume` returns false. A continuation resumed twice is a crash, and here an abandoned
    // thread may answer minutes after the deadline has already given up on it.
    let answer = OnceContinuation<PermissionStatus>()
    let deadlineTask = TaskBox()

    let thread = Thread {
      let status = probe()
      if answer.resume(returning: status) {
        // We won, so there is nothing left to time out. Canceling matters because this
        // runs under a loop: leaving the deadline task to "end on its own either way"
        // left one sleeping task per tick, each waking `deadline` later to discover it
        // had already lost. At a two-second cadence that doubled the loop's wakeups for
        // no work at all, which on a throttled Mac is what keeps the package out of its
        // deeper sleep states.
        deadlineTask.cancel()
      }
      // The thread got there eventually. Whoever gave up on it wants to know, because
      // that is the signal that `tccd` is answering again.
      if abandoned.value, let onLateAnswer {
        Task { await onLateAnswer() }
      }
    }
    thread.stackSize = 512 * 1024
    thread.start()

    // Unstructured on purpose: it must be able to outlive the call it bounds, since the
    // whole point is returning while the probe is still blocked.
    deadlineTask.set(
      Task {
        // A canceled sleep means the probe answered first; there is nothing to resolve.
        do { try await Task.sleep(for: deadline) } catch { return }
        // `resume` delivers only the first caller, so this tells us whether the deadline
        // actually won rather than merely fired after the probe had answered.
        if answer.resume(returning: .unknown) {
          abandoned.withLock { $0 = true }
          await onAbandon?()
        }
      })
    // `try?`: both racers resume with a status; nothing resumes this with an error.
    return (try? await answer.value()) ?? .unknown
  }

  /// Holds the deadline task so the probe thread can cancel it the moment it answers.
  ///
  /// The thread is started before the task exists and can win that race, so a cancel that
  /// arrives early is remembered and applied when the task lands.
  private struct TaskBox: Sendable {
    private let state = Locked<(task: Task<Void, Never>?, isCanceled: Bool)>((nil, false))

    func set(_ task: Task<Void, Never>) {
      let alreadyCanceled = state.withLock { state in
        if state.isCanceled { return true }
        state.task = task
        return false
      }
      if alreadyCanceled { task.cancel() }
    }

    func cancel() {
      let task: Task<Void, Never>? = state.withLock { state in
        state.isCanceled = true
        defer { state.task = nil }
        return state.task
      }
      task?.cancel()
    }
  }

  /// The gate that keeps a stalled `tccd` from costing a thread every two seconds.
  ///
  /// `boundedSyncProbe` deliberately ABANDONS a blocked thread, because a blocked `mach_msg`
  /// cannot be interrupted. That is right for one call and wrong under a loop:
  /// `PermissionsService` re-checks every two seconds forever, so a `tccd` that has stopped
  /// answering produced roughly thirty abandoned threads a minute, each holding a
  /// half-megabyte stack and a kernel thread port, until the process hit the per-task thread
  /// limit and died. Reproduced with a probe that never returns: thread count climbs
  /// linearly and nothing is ever reclaimed.
  ///
  /// Two rules, both about not making it worse:
  ///
  /// 1. **One probe at a time per target.** A second caller arriving while one is in flight
  ///    is answered `.unknown` rather than given its own thread. Coalescing them onto the
  ///    same task would be tidier and is wrong here: the point is to spawn nothing.
  /// 2. **Nothing at all while stalled.** Once a deadline has abandoned a thread, further
  ///    calls answer `.unknown` immediately and spawn nothing, until that abandoned thread
  ///    finally returns and clears the flag. So a stalled `tccd` costs exactly one leaked
  ///    thread in total rather than one per tick, and recovery is automatic.
  actor StalledProbeGate {
    private var inFlight: Set<String> = []
    private var stalled: Set<String> = []

    /// Whether the caller may spawn a probe thread for this target.
    func beginProbe(_ target: String) -> Bool {
      guard !stalled.contains(target), !inFlight.contains(target) else { return false }
      inFlight.insert(target)
      return true
    }

    func endProbe(_ target: String) { inFlight.remove(target) }

    func markStalled(_ target: String) {
      stalled.insert(target)
      inFlight.remove(target)
    }

    func clearStalled(_ target: String) { stalled.remove(target) }

    /// For tests.
    func isStalled(_ target: String) -> Bool { stalled.contains(target) }
  }

  static let probeGate = StalledProbeGate()

  /// Prompts for a permission the app is allowed to ask for.
  ///
  /// Kept separate from the probes on purpose. A check that prompts as a side effect turns
  /// a status page into a nag: the user opens Permissions, gets three dialogs, and learns
  /// to dismiss them without reading. Asking happens only where someone has been told why or
  /// has asked for the thing it unlocks; `UnansweredContacts` lists those places for Contacts.
  ///
  /// **This is the only `requestAccess` on a contact store in the shipped code.** One beside
  /// the read in `ContactsIngestor` would put the dialog up whenever the address book is read,
  /// and a fresh install's first act would be asking for Contacts before onboarding had said a
  /// word. `ContactsPromptPolicyTests` holds it here.
  ///
  /// Returns the status AFTER the prompt resolves, so a caller can act on the answer
  /// rather than polling for it.
  package func requestAccess(to id: PermissionID, bundleIdentifier: String) async
    -> PermissionStatus?
  {
    switch id {
    case .contacts:
      // Bounded, because a route waits on this and nobody may be at this Mac to answer. The
      // dialog stays up, and an answer given after the deadline lands in TCC as usual. Each
      // `try?` is a failure the status read below answers for: the request refusing, the
      // deadline passing, or the caller going away.
      let deadline = Self.consentPromptDeadline
      _ = try? await awaitContinuation(
        timeout: deadline,
        timeoutError: { TimedOut(after: deadline) },
        register: { (answer: OnceContinuation<Bool>) in
          let granted = try? await CNContactStore().requestAccess(for: .contacts)
          answer.resume(returning: granted ?? false)
        },
        abandon: { _ in }
      )
      return await contacts()

    case .notifications:
      guard Bundle.main.bundleIdentifier != nil else { return .unknown }
      _ = try? await UNUserNotificationCenter.current()
        .requestAuthorization(options: [.alert, .sound])
      return await notifications()

    case .automationMessages:
      // The ONLY place `askUserIfNeeded: true` is passed. There is no separate request
      // API for Apple Events (the consent dialog is a side effect of the check) so
      // requesting means deliberately doing the thing the probes avoid.
      //
      // On a thread of its own, like the probe: the call blocks until the person answers
      // the dialog, and a cooperative-pool thread held for that long is one the rest of the
      // server is waiting for. See `automation(bundleIdentifier:)`.
      //
      // Messages is opened first, in the background, because macOS answers only for a
      // target that is running: with Messages closed the check returns at once, nobody is
      // asked, and the page goes on saying Unknown.
      await Self.ensureRunning(bundleIdentifier)
      _ = await Self.boundedSyncProbe(deadline: Self.consentPromptDeadline) {
        Self.automationConsent(bundleIdentifier, askUserIfNeeded: true)
      }
      return await automation(bundleIdentifier: bundleIdentifier)

    default:
      // Nothing else can be prompted for. Full Disk Access requires the user to add
      // the app by hand in System Settings (macOS shows no dialog at all) and SIP is
      // a Recovery-mode setting. Returning `nil` says "there was nothing to ask" so
      // the caller re-reads the real status rather than trusting a made-up answer.
      return nil
    }
  }

  /// Opens the application without activating it, and waits a bounded time for it to be
  /// running. A launch that does not come up in time is left to the check that follows,
  /// which then answers Unknown as it would have anyway.
  private static func ensureRunning(_ bundleIdentifier: String) async {
    guard !ApplicationControl.isRunning(bundleIdentifier: bundleIdentifier),
      ApplicationControl.launch(bundleIdentifier: bundleIdentifier)
    else { return }
    // A `try?`: being canceled or running out of time both leave the check below to answer.
    _ = try? await poll(.every(.milliseconds(250)), within: .seconds(10)) { _ in
      ApplicationControl.isRunning(bundleIdentifier: bundleIdentifier) ? true : nil
    }
  }

  package func contacts() async -> PermissionStatus {
    switch CNContactStore.authorizationStatus(for: .contacts) {
    case .authorized: .granted
    case .denied: .denied
    case .restricted: .restricted
    case .notDetermined: .notDetermined
    @unknown default: .unknown
    }
  }

  package func notifications() async -> PermissionStatus {
    // `UNUserNotificationCenter.current()` does not fail gracefully outside an app
    // bundle: it raises `NSInternalInconsistencyException`, which is not catchable from
    // Swift and takes the process down. The server runs unbundled in development and
    // under a launch agent, so this is a normal configuration, not an edge case.
    //
    // A bundle identifier is the thing it actually requires, so that is what is checked.
    guard Bundle.main.bundleIdentifier != nil else { return .unknown }

    let settings = await UNUserNotificationCenter.current().notificationSettings()
    switch settings.authorizationStatus {
    case .authorized, .provisional, .ephemeral: return .granted
    case .denied: return .denied
    case .notDetermined: return .notDetermined
    @unknown default: return .unknown
    }
  }

  /// What SIP enforces, one protection at a time. See `SIPConfiguration`.
  ///
  /// `csr_check` is resolved dynamically because it is not in any public header: declaring
  /// it would be relying on a private symbol at link time, which breaks the build if it is
  /// ever removed. Resolved at runtime, its absence degrades to the `csrutil` fallback.
  ///
  /// Read-only: this is never something the app offers to change. Disabling SIP is a
  /// Recovery-mode operation and the app has no business attempting it.
  private typealias CSRCheck = @convention(c) (UInt32) -> Int32

  /// Resolved once per process so polling SIP does not invoke `dlopen(nil, RTLD_NOW)` on
  /// every tick.
  private static let csrCheck: CSRCheck? = {
    guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "csr_check") else { return nil }
    return unsafeBitCast(symbol, to: CSRCheck.self)
  }()

  package func systemIntegrityConfiguration() async -> SIPConfiguration? {
    if let check = Self.csrCheck {
      // Returns 0 when the protection is PERMITTED: that is, when SIP is not enforcing it.
      return SIPConfiguration(isAllowed: { check($0) == 0 })
    }
    return await csrutilFallback()
  }

  /// Shelling out only when the symbol is gone.
  private func csrutilFallback() async -> SIPConfiguration? {
    // Through `Subprocess`, so nothing parks a cooperative-pool thread for the length of
    // the call.
    guard
      let result = try? await Subprocess.run(
        "/usr/bin/csrutil", ["status"],
        output: .standardOutputOnly, timeout: .seconds(10)
      )
    else { return nil }
    return SIPConfiguration(csrutilStatus: result.text)
  }
}

// MARK: - The service

package actor PermissionsService {

  /// How often live status re-checks while a permission page is on screen AND the app is
  /// frontmost. Frequent enough that flipping a System Settings toggle updates the app while
  /// the user is still looking at it: the single biggest usability gap today.
  ///
  /// Both halves are required, because frontmost alone is not evidence anyone is reading the
  /// answer. The app was paying this cadence while the user sat on the dashboard, the log
  /// viewer, or any settings tab — none of which display a permission status.
  package static let liveRefreshInterval: Duration = .seconds(2)

  /// How often it re-checks otherwise — backgrounded, or headless, which is every server
  /// install.
  ///
  /// A tick is not free: it opens chat.db and reads a byte, spawns a half-megabyte-stack
  /// thread for an XPC round trip to `tccd`, `dlopen`s a framework, and asks the
  /// notification center. Measured at 0.8ms and, polled at the fast cadence with a leaked
  /// deadline task, about sixty of this process's sixty-six idle wakeups a minute. Nothing
  /// observes the
  /// answer when no one is looking at the page, and the reason the fast cadence exists —
  /// "granted it in System Settings and switched back" — is precisely the moment the service
  /// re-enters the live cadence, which re-checks immediately anyway. So the fast interval is
  /// not what makes that case feel instant; `enterLiveIfNeeded` is.
  package static let idleRefreshInterval: Duration = .seconds(60)

  private let probe: any PermissionProbing
  private let logger: Logger
  /// What the monitor loop sleeps on between checks. Injected so a cadence test advances
  /// time rather than waiting it out; the default is the wall clock.
  private let clock: any Clock<Duration>
  private let onChange: @Sendable (PermissionID, PermissionStatus, PermissionStatus) async -> Void

  private var states: [PermissionID: PermissionState] = [:]
  private var sipConfiguration: SIPConfiguration?
  private let monitorTask = OwnedTask()
  /// A prompt nobody is waiting on. See `beginAskingIfNeverAsked`.
  private let askTask = OwnedTask()
  /// Defaults to false so a headless server — which never calls `setForeground` — takes
  /// the idle cadence without having to know this exists.
  private var isForeground = false
  /// Whether a view that actually DISPLAYS permission status is on screen.
  ///
  /// Defaults to false for the same reason `isForeground` does: a server with no UI
  /// attached never calls `setWatching` and must not be the one configuration that pays the
  /// fast cadence forever.
  private var isWatched = false
  /// What the last `setWatching` said. Read by the app's tests, which hold the order the
  /// app's toggles land in.
  var isWatching: Bool { isWatched }
  /// Each element is every status, so a follower that fell behind needs only the newest.
  private let followers = Broadcaster<[PermissionID: PermissionStatus]>(.latest)

  /// - Parameter probe: no default, deliberately. The real one can put macOS's own dialog on
  ///   screen and wait two minutes for an answer, so a composition that said nothing would
  ///   have a test asking the developer for their contacts.
  package init(
    probe: any PermissionProbing,
    logger: Logger = Logger(label: "bluebubbles.permissions"),
    clock: any Clock<Duration> = ContinuousClock(),
    onChange: @escaping @Sendable (PermissionID, PermissionStatus, PermissionStatus) async -> Void =
      { _, _, _ in }
  ) {
    self.probe = probe
    self.logger = logger
    self.clock = clock
    self.onChange = onChange
  }

  /// The declared list. Order is the order onboarding presents them.
  package nonisolated var permissions: [Permission] { Self.catalog }

  /// The same list, reachable without an instance.
  ///
  /// A service manifest declares a `PermissionID` and nothing else: the human title lives
  /// here, in the layer that can probe the permission, so anything rendering a manifest's
  /// permissions needs this lookup and has no reason to hold a running service to get it.
  package static let catalog: [Permission] = declarations.map(\.permission)

  /// One catalog entry: what a person is told about a permission, and how it is checked.
  ///
  /// The probe is part of the entry rather than a `switch` beside the list, so the list
  /// cannot gain a permission nothing checks. See `PermissionProbe`.
  package struct Declaration: Sendable {
    package let probe: PermissionProbe
    package let permission: Permission

    package init(probe: PermissionProbe, _ permission: Permission) {
      self.probe = probe
      self.permission = permission
    }
  }

  /// Every permission this binary declares, in the order onboarding presents them.
  package static let declarations: [Declaration] = [
    Declaration(
      probe: .fullDiskAccess,
      Permission(
        id: .fullDiskAccess,
        title: "Full Disk Access",
        why: "Read your Messages database",
        requirement: .required,
        settingsPane: SettingsPane.fullDiskAccess,
        // The step users most often get half-right: the app must be added by hand
        // and then relaunched before the grant takes effect.
        requiresRelaunch: true
      )
    ),
    Declaration(
      probe: .automation(bundleIdentifier: messagesBundleIdentifier),
      Permission(
        id: .automationMessages,
        title: "Automation → Messages",
        why: "Send messages without the Private API",
        // Required only when the Private API is unavailable; with it, sending does
        // not go through AppleScript at all.
        requirement: .feature("Sending without the Private API"),
        settingsPane: SettingsPane.automation,
        canPrompt: true
      )
    ),
    Declaration(
      probe: .contacts,
      Permission(
        id: .contacts,
        title: "Contacts",
        why: "Show names instead of phone numbers",
        requirement: .recommended,
        settingsPane: SettingsPane.contacts,
        canPrompt: true
      )
    ),
    Declaration(
      probe: .notifications,
      Permission(
        id: .notifications,
        title: "Notifications",
        why: "Alert you when something needs attention",
        requirement: .recommended,
        settingsPane: SettingsPane.notifications,
        canPrompt: true
      )
    ),
    Declaration(
      probe: .systemIntegrityProtection,
      Permission(
        id: .systemIntegrityProtection,
        // The row says Off or On beside it (`PermissionGuidance.statusLabel`), so the title
        // names the protection, not the state the Private API wants it in.
        title: "System Integrity Protection",
        why: "Off lets the Private API add reactions, edit and unsend, typing indicators "
          + "and group management",
        requirement: .feature("Private API"),
        // Deliberately no settings pane: this is a Recovery-mode operation and there
        // is nothing to deep-link to.
        settingsPane: nil
      )
    ),
  ]

  /// A permission's human title, or its raw identifier when this binary does not know it.
  ///
  /// The fallback matters: the set of permissions is open (`PermissionID` is a raw value), so
  /// a manifest can name one this catalog does not define, and dropping it from the list
  /// would hide exactly the declaration the list exists to show.
  package static func title(for id: PermissionID) -> String {
    catalog.first { $0.id == id }?.title ?? id.rawValue
  }

  // MARK: Checking

  /// Messages.app: the only automation target the server drives.
  static let messagesBundleIdentifier = "com.apple.MobileSMS"

  /// Prompts for a permission, then re-checks it.
  ///
  /// The re-check is the point: the prompt's own return value tells you what the user
  /// tapped, while the status is what the system actually recorded, and for Automation
  /// those can differ. Storing the re-checked value keeps the page honest.
  ///
  /// Broadcast, because an answer is the one change this process knows about the moment it
  /// happens. Left to the next tick, a server with nobody on a permission page would take the
  /// idle cadence to index the address book it has just been given.
  @discardableResult
  package func request(_ id: PermissionID) async -> PermissionStatus {
    _ = await probe.requestAccess(
      to: id,
      bundleIdentifier: Self.messagesBundleIdentifier
    )
    let status = await check(id)
    broadcast(states.mapValues(\.status))
    return status
  }

  /// Prompts only if macOS has never asked.
  ///
  /// For a caller that is not a button saying "Request Access": re-prompting is impossible
  /// once answered, but `request` would still spend a probe and a broadcast finding that out.
  package func requestIfNeverAsked(_ id: PermissionID) async {
    guard await check(id) == .notDetermined else { return }
    await request(id)
  }

  /// `requestIfNeverAsked` for a caller that must not wait for a person to answer: a server
  /// finishing its start. Owned here rather than left to run, so it ends with the monitoring.
  package func beginAskingIfNeverAsked(_ id: PermissionID) {
    askTask.run { [weak self] in await self?.requestIfNeverAsked(id) }
  }

  package func check(_ id: PermissionID) async -> PermissionStatus {
    let status: PermissionStatus
    // The entry's own probe. A permission this binary does not declare has nothing to check
    // it with, and is honestly `.unknown`.
    switch Self.declarations.first(where: { $0.permission.id == id })?.probe {
    case .fullDiskAccess: status = await probe.fullDiskAccess()
    case .automation(let bundleIdentifier):
      status = await probe.automation(bundleIdentifier: bundleIdentifier)
    case .contacts: status = await probe.contacts()
    case .notifications: status = await probe.notifications()
    case .systemIntegrityProtection:
      // A read that fails keeps the last answer, as the guard below does for the status.
      sipConfiguration = await probe.systemIntegrityConfiguration() ?? sipConfiguration
      status = sipConfiguration?.permissionStatus ?? .unknown
    case nil: status = .unknown
    }

    let previous = states[id]?.status

    // An inconclusive probe does not overwrite what we already know.
    //
    // `.unknown` means the check could not run: a `tccd` that did not answer inside
    // `tccProbeDeadline`, most often. Storing it throws away a good answer and makes the
    // next successful probe look like a change, so the UI flickered "not available" and
    // the home dashboard flashed a missing-permission banner on a permission that was
    // granted throughout. Keeping the last known answer is both more accurate and quieter;
    // a permission that is genuinely gone reports `.denied`, not `.unknown`.
    guard !(status == .unknown && previous != nil && previous != .unknown) else {
      return previous ?? status
    }
    states[id] = PermissionState(id: id, status: status)

    if let previous, previous != status {
      // A permission revoked after setup (which happens on OS upgrades) is reported
      // at the moment it breaks rather than surfacing later as unexplained failures.
      logger.info(
        "Permission changed",
        metadata: [
          "permission": .string(id.rawValue),
          "from": .string(previous.rawValue),
          "to": .string(status.rawValue),
        ])
      await onChange(id, previous, status)
    }
    return status
  }

  @discardableResult
  package func checkAll() async -> [PermissionID: PermissionStatus] {
    var result: [PermissionID: PermissionStatus] = [:]
    for permission in permissions {
      result[permission.id] = await check(permission.id)
    }
    broadcast(result)
    return result
  }

  /// The results of every check this service runs, for observers that want the answer
  /// without asking the question themselves.
  ///
  /// The monitor probes and everyone else listens. Each automation probe spawns a thread to
  /// ask TCC, so a second loop asking the same question would double the expensive one.
  package func stream() -> AsyncStream<[PermissionID: PermissionStatus]> {
    // SEEDED with what is already known, rather than only reporting the next change.
    //
    // This service starts before everything else and checks immediately, so by the time
    // any UI subscribes the answers are already here — and a subscriber that waited for
    // the next broadcast waited out the IDLE cadence for them: sixty seconds.
    //
    // What that looked like: `PermissionsModel.unsatisfiedRequiredCount` reads
    // `statuses[id] ?? .notDetermined`, and exactly one permission in the catalog is
    // `.required`, so an empty map is indistinguishable from "Full Disk Access is
    // missing". Home opened saying one required permission was missing on a Mac that had
    // granted it. Opening the Permissions page set `isWatched`, which re-checks at once,
    // which broadcast — so the page was green and Home was right again on the way back,
    // and the symptom read as the count being stale rather than never delivered.
    //
    // Every other follow in this app seeds; see `AlertsModel.attach` and
    // `followPublishedAddress`. This was the one that did not.
    states.isEmpty ? followers.stream() : followers.stream(startingWith: states.mapValues(\.status))
  }

  private func broadcast(_ states: [PermissionID: PermissionStatus]) {
    followers.send(states)
  }

  /// The detail behind `.systemIntegrityProtection`, from the last check. Asks no question of
  /// its own, for the same reason `stream` does not.
  package func systemIntegrity() -> SIPConfiguration? { sipConfiguration }

  package func status(of id: PermissionID) -> PermissionStatus {
    states[id]?.status ?? .unknown
  }

  /// Whether every REQUIRED permission is granted. What onboarding gates on.
  package func requiredPermissionsSatisfied() -> Bool {
    permissions
      .filter { $0.requirement.isRequired }
      .allSatisfy { states[$0.id]?.status == .granted }
  }

  package func unsatisfiedRequired() -> [Permission] {
    permissions.filter { $0.requirement.isRequired && states[$0.id]?.status != .granted }
  }

  // MARK: Live status

  /// Starts continuous re-checking.
  ///
  /// This is what makes the page feel correct: granting a permission in System Settings and
  /// switching back shows it granted, with no relaunch and no navigating away and back.
  package func startMonitoring() {
    guard !monitorTask.isRunning else { return }
    beginMonitoring()
  }

  /// Starts the loop, replacing one already running.
  private func beginMonitoring() {
    let clock = self.clock
    monitorTask.run { [weak self] in
      while !Task.isCancelled {
        // ENDS when the owner goes, rather than ticking on forever against a nil. The
        // `OwnedTask` is canceled with its owner too; this is the half that does not wait
        // for that release to reach it. Each live iteration spawns a half-megabyte-stack
        // thread per bounded probe, so a loop outliving its owner was not free.
        //
        // The strong reference is taken and dropped within the iteration.
        guard let self else { return }
        await self.checkAll()
        do { try await clock.sleep(for: await self.refreshInterval) } catch { return }
      }
    }
  }

  package func stopMonitoring() async {
    await monitorTask.stop()
    await askTask.stop()
  }

  /// Whether the fast cadence is earned.
  ///
  /// Both halves, and neither is sufficient. Frontmost without a page displaying status is
  /// the dashboard or the log viewer, where nothing renders the answer. A page on screen in
  /// a backgrounded app is a window behind another window, where the same is true — and
  /// where the user is, by definition, somewhere else, so activation will re-check the
  /// moment they come back.
  var isLive: Bool { isForeground && isWatched }

  /// The cadence the loop is entitled to.
  var refreshInterval: Duration {
    isLive ? Self.liveRefreshInterval : Self.idleRefreshInterval
  }

  /// Tells the service whether the app is frontmost.
  ///
  /// Entering the live cadence re-checks at once rather than waiting out a sleep, which
  /// makes "grant it in System Settings, switch back" faster than any fixed cadence rather
  /// than slower. Leaving it changes nothing immediately: the in-flight sleep
  /// finishes and the next one reads the idle interval.
  package func setForeground(_ active: Bool) {
    guard active != isForeground else { return }
    let wasLive = isLive
    isForeground = active
    enterLiveIfNeeded(wasLive: wasLive)
  }

  /// Tells the service whether a view that displays permission status is on screen.
  ///
  /// Called by the pages that render it — the permissions settings tab and the onboarding
  /// step — rather than inferred, because the service cannot see the view hierarchy and
  /// guessing from "the app is open" over-approximates it.
  package func setWatching(_ watching: Bool) {
    guard watching != isWatched else { return }
    let wasLive = isLive
    isWatched = watching
    enterLiveIfNeeded(wasLive: wasLive)
  }

  /// Restarts the loop when, and only when, the cadence has just become live.
  ///
  /// The restart is what delivers the immediate re-check: `startMonitoring`'s loop probes
  /// before its first sleep. Falling OUT of live deliberately does not restart — there is
  /// nothing urgent to report and the in-flight sleep costs nothing to finish.
  private func enterLiveIfNeeded(wasLive: Bool) {
    guard isLive, !wasLive, monitorTask.isRunning else { return }
    beginMonitoring()
  }

  // MARK: Preflight

  /// Whether a service may start.
  ///
  /// Wired into `ServiceRegistry`'s permission gate, so a service whose permission is
  /// missing reports `.inactive` with a precise reason instead of failing obscurely the
  /// first time it touches something.
  package func permissionCheck() -> @Sendable (PermissionID) async -> Bool {
    { [weak self] id in
      guard let self else { return false }
      return await self.check(id) == .granted
    }
  }
}
