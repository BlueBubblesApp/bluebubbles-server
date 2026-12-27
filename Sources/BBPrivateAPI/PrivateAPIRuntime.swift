//  PrivateAPIRuntime
//  The Private API as a registry service.
//
//  Gated rather than conditional: when the Private API is off, this service simply declines
//  to run and reports `.inactive`, so "off" is a state the UI can show rather than an
//  absence.
//
//  See `docs/agents/private-api.md`.

import BBCore
import BBDiagnostics
import BBPrivateAPIContract
import BBServiceKit
import Foundation
import Logging

/// How one app's helper is injected: the dylib, and the environment it reads at load time.
package struct HelperInjection: Sendable, Equatable {
  package var dylibPath: String
  /// What the helper reads from its environment, which is the only channel it has at load
  /// time; see `HelperHost.injectionEnvironment(faceTimeIdleCameraOff:)`.
  package var environment: [String: String]

  package init(dylibPath: String, environment: [String: String] = [:]) {
    self.dylibPath = dylibPath
    self.environment = environment
  }
}

/// Everything the service needs that it should not decide for itself.
package struct PrivateAPIConfiguration: Sendable {
  package var isEnabled: Bool
  /// The helpers the server injects, by host, each with its own dylib and environment.
  ///
  /// A host with no entry is not injected by the server. With no entry at all the server
  /// only listens: a helper installed some other way still connects.
  package var injections: [HelperHost: HelperInjection]
  package var injectionPolicy: InjectionPolicy
  /// Designated requirement a Swift-helper peer must satisfy on the socket transport.
  package var peerRequirement: String?
  package var socketPath: String?

  package init(
    isEnabled: Bool,
    injections: [HelperHost: HelperInjection] = [:],
    injectionPolicy: InjectionPolicy = .legacy,
    peerRequirement: String? = nil,
    socketPath: String? = nil
  ) {
    self.isEnabled = isEnabled
    self.injections = injections
    self.injectionPolicy = injectionPolicy
    self.peerRequirement = peerRequirement
    self.socketPath = socketPath
  }
}

package actor PrivateAPIRuntime {

  private var configuration: PrivateAPIConfiguration
  private let logger: Logger
  /// How a person is told: a title and a sentence. The composition root passes an
  /// `AlertCenterReporter`'s `raise`, which decides where the alert is filed.
  private let alerts: (@Sendable (_ title: String, _ detail: String) async -> Void)?

  private let transport: SocketTransport
  package let client: PrivateAPIClient
  /// One injector per app. Messages and FaceTime are separate processes with separate
  /// dylibs and separate sockets, so they inject, fail and retry independently.
  private var injectors: [HelperHost: DylibInjector] = [:]
  /// Serializes `injectManagedApp`, `reinject`, and `stopInjecting` per host so concurrent
  /// requests cannot overlap two kills/relaunches or replace an active injector mid-flight.
  private var injectionGates: [HelperHost: OneAtATime] = [:]
  /// Registrations, and anyone waiting for one. Its own type because it is state with
  /// rules; see `RegistrationLatch`, which also carries why the count is a count.
  private let registrations = RegistrationLatch()
  private let eventPump = OwnedTask()

  package init(
    configuration: PrivateAPIConfiguration,
    alerts: (@Sendable (_ title: String, _ detail: String) async -> Void)? = nil,
    logger: Logger = Logger(label: "bluebubbles.privateapi.service")
  ) {
    self.configuration = configuration
    self.alerts = alerts
    self.logger = logger

    // ONE transport, and it is the verifiable one. There is deliberately no loopback TCP
    // alternative: it cannot identify its peer, so any local process could connect and drive
    // the Private API. The socket lives inside Messages' container, where a sandboxed helper
    // can reach it; see `SocketLocation`.
    self.transport = SocketTransport(
      socketPath: configuration.socketPath,
      validator: configuration.peerRequirement.map {
        CodeSignaturePeerValidator(requirement: $0, logger: logger)
      } ?? CodeSignaturePeerValidator.messagesApp(logger: logger),
      logger: logger
    )
    self.client = PrivateAPIClient(transport: transport)
  }

  /// Whether the helper injected into `host` has registered.
  package func isConnected(to host: HelperHost) async -> Bool {
    await transport.isConnected(to: host)
  }

  /// How long the whole start may take before the server gives up on it.
  ///
  /// Generous: injection quits and relaunches Messages, which is seconds on a busy Mac, and
  /// a deadline that fires on a slow machine would disable a working Private API. It covers
  /// one attempt given the injector's whole slow-launch grace (`registrationTimeout` plus
  /// `slowLaunchAllowance`, two minutes) with room for the quit and relaunch around it, so a
  /// cold launch on a slow disk is waited for rather than cut off by this ceiling instead.
  package static let startDeadline = Duration.seconds(180)

  /// Whether the last start completed, timed out, or was never attempted.
  ///
  /// Read by the UI so "the Private API is on" and "the Private API is working" stop being
  /// the same claim on screen.
  package private(set) var startOutcome: StartOutcome = .notStarted

  package enum StartOutcome: Sendable, Equatable {
    case notStarted
    case disabled
    case running
    /// The start did not finish inside `startDeadline`. The server continues without it.
    case timedOut
    case failed(String)
  }

  /// What a screen draws: whether the last start finished, and whether a helper is talking.
  ///
  /// Both together, because the two questions have four answers and a screen needs to tell
  /// "switched on and waiting for the helper" from "switched on and the helper is here".
  package struct State: Sendable, Equatable {
    package let outcome: StartOutcome
    /// Which helpers are registered. There is one socket per app, and the two come and go
    /// separately: the FaceTime helper can be down while every Messages route works.
    package let connectedProcesses: Set<HelperHost>
    /// The protocol version each registered helper reported. Always
    /// `HelperProtocol.version` for a registered helper, because the transport refuses any
    /// other; recorded so a screen or a diagnostic report shows what was measured rather
    /// than what is assumed.
    package let protocolVersions: [HelperHost: Int]
    /// The reads each registered helper reported meeting a class or selector its macOS
    /// lacks, by host. Each one is a field answering its default where a value
    /// was expected, so a screen says so beside "connected" rather than leaving it to the
    /// log; see `HelperMissingSelector`.
    package let missingSelectors: [HelperHost: HelperMissingSelectorReport]
    /// What the Messages helper reported resolving when it registered, or nil before it has.
    /// The fact every version gate reads before the catalog's table, carried here so the app's
    /// features cards decide from it too (`CapabilityConditions`).
    package let capabilityReport: HelperCapabilityReport?

    package init(
      outcome: StartOutcome, connectedProcesses: Set<HelperHost> = [],
      protocolVersions: [HelperHost: Int] = [:],
      missingSelectors: [HelperHost: HelperMissingSelectorReport] = [:],
      capabilityReport: HelperCapabilityReport? = nil
    ) {
      self.outcome = outcome
      self.connectedProcesses = connectedProcesses
      self.protocolVersions = protocolVersions
      self.missingSelectors = missingSelectors
      self.capabilityReport = capabilityReport
    }

    /// Every helper's missing selectors as one sorted list, for a screen that names them.
    package var allMissingSelectors: [HelperMissingSelector] {
      Array(Set(missingSelectors.values.flatMap(\.selectors))).sorted()
    }

    /// Whether ANY helper is registered: Messages', FaceTime's, or both. For a screen
    /// summarizing the Private API as a whole; a gate asks about one helper instead.
    package var isConnected: Bool { !connectedProcesses.isEmpty }

    package var isMessagesHelperConnected: Bool {
      connectedProcesses.contains(.messages)
    }
    package var isFaceTimeHelperConnected: Bool {
      connectedProcesses.contains(.faceTime)
    }
  }

  package var state: State {
    get async {
      State(
        outcome: startOutcome,
        connectedProcesses: await transport.connectedProcesses,
        protocolVersions: await transport.protocolVersions,
        missingSelectors: await transport.missingSelectors,
        capabilityReport: await transport.reportedCapabilities(of: .messages))
    }
  }

  /// Each element is the whole state, so a follower that fell behind needs only the newest.
  private let stateFollowers = Broadcaster<State>(.latest)

  /// The state, again whenever it changes: a start finishing or overrunning, a helper
  /// registering, a helper's socket closing. The newest is kept for a slow consumer. A
  /// consumer that needs the state before the first change reads `state`.
  package func states() -> AsyncStream<State> {
    stateFollowers.stream()
  }

  private func publishState() async {
    guard stateFollowers.hasFollowers else { return }
    stateFollowers.send(await state)
  }

  /// Bounded, so a Private API that cannot come up does not take the server with it.
  ///
  /// Everything inside is best-effort by design; what this adds is a ceiling. Injection
  /// quits and relaunches somebody else's app and then waits for a helper inside it to call
  /// back, and every step of that is at the mercy of processes this one does not control.
  /// Without a deadline the whole server start waits on the slowest of them: observed as a
  /// server whose port was open and which answered nothing, because startup never finished.
  ///
  /// A timeout is NOT a failure of the server. The Private API is optional; the documented
  /// position is that running without it is a supported configuration, not a degraded one.
  /// So the deadline logs, alerts, records the outcome, and returns: it does not throw.
  package func start() async throws {
    guard configuration.isEnabled else {
      logger.info("Private API is disabled; not starting")
      startOutcome = .disabled
      await publishState()
      return
    }

    // A THROWN error still propagates. Injecting Messages is fatal when the Messages
    // Private API is switched on and cannot be injected (the server says so rather than
    // running half-configured) and the deadline must not quietly downgrade that to a
    // warning. Only OVERRUNNING is handled here; failing is still failing.
    enum Outcome {
      case finished
      case threw(any Error)
      case overran
    }

    // A group racing a sleeper rather than `withTimeout`, because overrunning is not an
    // error here and a `TimedOut` thrown from inside the start must stay one. The group waits
    // for the start once it is canceled, so this bounds the wait only as far as the start
    // honors cancellation; the registration wait inside it does.

    let outcome = await withTaskGroup(of: Outcome.self) { group in
      group.addTask { [weak self] in
        do {
          try await self?.startUnbounded()
          return .finished
        } catch {
          return .threw(error)
        }
      }
      group.addTask {
        // A canceled sleep is the CALLER going away, not the deadline passing: reported as
        // the cancellation it is, not as a start that took too long.
        do {
          try await Task.sleep(for: Self.startDeadline)
          return .overran
        } catch {
          return .threw(CancellationError())
        }
      }
      let first = await group.next() ?? .overran
      group.cancelAll()
      return first
    }

    if case .threw(let error) = outcome, error is CancellationError {
      // Stopped while starting: nothing failed, and nothing is worth an error line.
      throw error
    }
    if case .threw(let error) = outcome {
      startOutcome = .failed(describe(error))
      logger.error(
        "Private API start failed",
        metadata: ["error": .string(Redaction.identifiers(in: String(describing: error)))])
      await publishState()
      throw error
    }
    let completed = { if case .finished = outcome { return true } else { return false } }()

    guard completed else {
      startOutcome = .timedOut
      await publishState()
      await raise(
        "The Private API did not finish starting",
        detail: "It took longer than \(Int(Self.startDeadline.components.seconds)) seconds "
          + "to inject and connect, so the server carried on without it. Reactions, "
          + "editing, unsending and typing indicators are unavailable until it connects. "
          + "Quitting and reopening Messages usually clears this."
      )
      return
    }
    if case .notStarted = startOutcome { startOutcome = .running }
    await publishState()
  }

  private func startUnbounded() async throws {
    try await transport.start()
    startEventPump()

    guard !configuration.injections.isEmpty else {
      // Listening only. A helper installed by other means still connects, which is how
      // a MacForge-style installation would work.
      logger.info("Private API listening; injection is not managed by the server")
      return
    }

    // Each app is injected only if ITS OWN switch is on. They are independent: different
    // dylibs, different processes, different sockets, so FaceTime can be injected on a
    // server that does not use the Messages Private API at all, and vice versa.
    if let messages = configuration.injections[.messages] {
      // Messages' failure IS fatal: if the Messages Private API is switched on and
      // cannot be injected, the server should say so rather than run half-configured.
      try await injectManagedApp(.messages, messages, required: true)
    }

    // FaceTime, when its own switch is on. Best effort rather than fatal: a Mac that
    // cannot inject FaceTime must still get a working Messages helper rather than a
    // server that refuses to start. The failure is raised as an alert either way, so it
    // is reported rather than swallowed. The one error it can still throw, a cancellation,
    // is the start ending, which the deadline or the stop that caused it already reports.
    if let faceTime = configuration.injections[.faceTime] {
      _ = try? await injectManagedApp(.faceTime, faceTime, required: false)
    }
  }

  private func gate(for host: HelperHost) -> OneAtATime {
    if let existing = injectionGates[host] { return existing }
    let created = OneAtATime()
    injectionGates[host] = created
    return created
  }

  /// Quits an app and relaunches it with its helper inserted.
  ///
  /// - Parameter required: whether a failure should propagate. A failure is always
  ///   reported; this only decides whether the caller treats it as fatal.
  @discardableResult
  private func injectManagedApp(
    _ host: HelperHost,
    _ injection: HelperInjection,
    required: Bool
  ) async throws -> Bool {
    try await gate(for: host).run {
      try await performInjectManagedApp(host, injection, required: required)
    }
  }

  /// The serialized body of `injectManagedApp`, called only while holding `gate(for: host)`.
  @discardableResult
  private func performInjectManagedApp(
    _ host: HelperHost,
    _ injection: HelperInjection,
    required: Bool
  ) async throws -> Bool {
    let applicationName = host.displayName
    let injector = DylibInjector(
      target: DylibInjector.Target(
        applicationName: applicationName,
        bundleIdentifier: host.bundleIdentifier,
        dylibPath: injection.dylibPath,
        environment: injection.environment
      ),
      policy: configuration.injectionPolicy,
      logger: logger
    )
    injectors[host] = injector
    // Snapshotted BEFORE the app is touched, so a registration that lands while we are
    // still setting up still counts, and the one already in place does not.
    let baseline = await registrations.count(of: host)

    // Verified before anything is quit. Discovering an architecture mismatch AFTER
    // killing the user's Messages is a bad trade, and this is the failure dyld reports
    // only on stderr.
    do {
      try await injector.verify()
    } catch {
      await raise(
        "The \(applicationName) Private API helper cannot be injected",
        detail: describe(error)
      )
      if required { throw error }
      return false
    }

    do {
      try await injector.inject { [weak self] timeout in
        await self?.awaitRegistration(
          process: host, after: baseline, timeout: timeout
        ) ?? false
      }
      return true
    } catch is CancellationError {
      // The start deadline or a stop, never the helper failing: the deadline raises its own
      // alert, and this one would name SIP for an injection that was only cut short.
      throw CancellationError()
    } catch {
      await raise(
        "The \(applicationName) Private API helper did not start",
        detail: describe(error)
      )
      if required { throw error }
      return false
    }
  }

  /// Restarts one managed app with its helper injected.
  ///
  /// This is what the restart endpoints call. Restarting an app WITHOUT injection silently
  /// drops the Private API: the app comes back looking healthy and every Private API route
  /// starts reporting the helper as unavailable, so a plain relaunch is never the right
  /// thing to do when the server manages injection.
  ///
  /// Returns false when this app is not managed here, so a caller can fall back to a plain
  /// restart rather than reporting a failure.
  /// Replaces the configuration without restarting anything.
  ///
  /// Exists so a settings change can re-inject ONE app. `reinject` reads the injection out
  /// of `configuration`, so a stale one would relaunch the app
  /// with the value it already had, which looks exactly like the setting not working.
  package func reconfigure(_ configuration: PrivateAPIConfiguration) {
    self.configuration = configuration
  }

  /// Stops managing one app's injection, leaving every other app alone.
  ///
  /// For a helper being switched OFF. The app keeps running with the dylib it already loaded
  /// until something relaunches it: the same as before, since nothing un-injects a live
  /// process; what this avoids is disturbing the OTHER app to achieve it.
  package func stopInjecting(_ host: HelperHost) async {
    // Interrupt any in-flight injector right away so waiting for the host's gate does not
    // stall behind a retry backoff, then clear the slot once its turn finishes.
    await injectors[host]?.stop()
    do {
      try await gate(for: host).run {
        await injectors[host]?.stop()
        injectors[host] = nil
      }
    } catch {
      // Canceled while waiting for the turn: still stop and clear the slot so teardown never
      // leaves a live injector behind.
      await injectors[host]?.stop()
      injectors[host] = nil
    }
  }

  package func reinject(_ host: HelperHost) async throws -> Bool {
    try await gate(for: host).run {
      guard let injection = configuration.injections[host] else { return false }
      await injectors[host]?.stop()
      return try await performInjectManagedApp(host, injection, required: true)
    }
  }

  package func stop() async {
    for injector in injectors.values { await injector.stop() }
    injectors.removeAll()
    await transport.stop()
    // After the transport, which finishes the stream the pump reads, so the wait is for a
    // body already on its way out.
    await eventPump.stop()
    await registrations.releaseAll()
    await publishState()
  }

  // MARK: - Registration

  /// Watches for the helper's `ping`, which is the only positive proof injection worked.
  ///
  /// Messages launching proves nothing: when dyld declines an inserted library it carries
  /// on without it, so the app comes up looking perfectly healthy.
  private func startEventPump() {
    let transport = self.transport
    eventPump.run { [weak self] in
      for await event in await transport.events {
        guard let self else { return }
        if case .helperRegistered(let host, _, let rung) = event {
          // Logged where an operator will see it. The helper cannot report this
          // itself: os_log from an injected dylib inside a sandboxed host does not
          // reliably reach `log show`, measured on macOS 26.5.2, so the capability
          // travels in the registration handshake and is surfaced here.
          self.logger.info(
            "Helper registered",
            metadata: [
              "process": .string(host.rawValue),
              "inboundEvents": .string(rung ?? "unreported"),
            ])
          if rung == "none" {
            self.logger.warning(
              "The helper attached to no inbound-event source on this macOS; typing indicators will not be delivered"
            )
          }
          await self.registrationObserved(process: host)
          await self.publishState()
        }
        if case .helperRefused(let host, let reason) = event {
          await self.helperRefused(host: host, reason: reason)
        }
        if case .helperDisconnected = event {
          await self.publishState()
        }
        // The transport has already logged each new entry; the state is what a screen draws.
        if case .helperSelectorsMissing = event {
          await self.publishState()
        }
      }
    }
  }

  /// A helper connected and the transport refused it. Raised, because it is otherwise
  /// indistinguishable from a helper that never arrived: every route says it is not
  /// connected, and nothing says why.
  private func helperRefused(host: HelperHost?, reason: String) async {
    let name = host?.displayName ?? "an unknown app"
    await raise(
      "The \(name) Private API helper does not match this server",
      detail: "The server refused the helper in \(name) because \(reason). Its Private API "
        + "features are unavailable until a helper from this build connects. Restarting "
        + "\(name) from the server injects the matching helper."
    )
  }

  private func registrationObserved(process: HelperHost) async {
    await registrations.observe(process)
  }

  private func awaitRegistration(
    process: HelperHost, after baseline: Int, timeout: Duration
  ) async -> Bool {
    await registrations.wait(for: process, after: baseline, timeout: timeout)
  }

  // MARK: - Reporting

  /// A failure here is a normal, reportable state: the Private API is an enhancement, and
  /// the server keeps running without it.
  private func raise(_ title: String, detail: String) async {
    logger.error("\(title)", metadata: ["detail": .string(Redaction.identifiers(in: detail))])
    await alerts?(title, detail)
  }

  private func describe(_ error: any Error) -> String {
    switch error {
    case DylibInjectionError.architectureMismatch(let dylib, let parent):
      // Named explicitly because it is invisible otherwise: dyld skips the library and
      // Messages starts normally, so the only symptom is a helper that never connects.
      return """
        The helper dylib is built for \(dylib.joined(separator: ", ")) but Messages \
        runs \(parent.joined(separator: ", ")). dyld will not load it, and it does \
        not report an error: Messages simply starts without it.
        """
    case DylibInjectionError.dylibMissing(let path):
      return "No helper dylib at \(path)."
    case DylibInjectionError.parentApplicationMissing(let name):
      return "\(name).app was not found. The server may lack Full Disk Access."
    default:
      return DiagnosticText.sentence(for: error)
    }
  }
}
