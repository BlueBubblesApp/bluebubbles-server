//  ServiceRegistry+Lifecycle
//  Starting, stopping and restarting services, each through its own lane, and the
//  supervision that retries a start that threw.
//
//  Its own file so a reader changing how a service comes up or goes down reads the lifecycle
//  and not the registry around it. What each step decides is `ServiceMachine`'s; this file
//  feeds it what happened and carries out what it asks for. The state it works on is declared
//  in `ServiceRegistry.swift`, because an extension cannot hold stored properties.

import BBCore
import BBSettings
import Foundation
import Logging

extension ServiceRegistry {

  typealias Machine = ServiceMachine<any Service>

  // MARK: - The whole graph

  package func startAll() async throws {
    startOrder = try resolveStartOrder()
    logger.info(
      "Starting services",
      metadata: [
        "order": .string(startOrder.map(\.rawValue).joined(separator: " -> "))
      ])

    isStopped = false
    startup = DeferredDuringStartup()
    await markSwitchedOffAhead()
    for id in startOrder {
      guard !isStopped else {
        startup = nil
        return
      }
      await start(id)
    }
    guard !isStopped else {
      startup = nil
      return
    }
    let deferred = startup ?? DeferredDuringStartup()
    startup = nil
    startLivenessPolling()

    // Anything that arrived while we were coming up, applied once now that every
    // service exists and can be asked about it.
    if !deferred.change.changedKeys.isEmpty {
      logger.debug(
        "Applying settings changes deferred during startup",
        metadata: [
          "keys": .string(deferred.change.changedKeys.sorted().joined(separator: ", "))
        ])
      await apply(deferred.change)
    }
    if !isStopped, !deferred.grants.isEmpty {
      await permissionsGranted(deferred.grants)
    }
  }

  /// Records, before anything starts, which services are switched off or stranded behind one
  /// that is, so they read as off from the first health snapshot.
  ///
  /// Without it they read `.waiting(on: .queued)` until startup reaches them, and Home counts
  /// as waiting services that were never going to run. Only the two answers that need no
  /// instance are given here; a gate (`canRun`) needs the service built. `start` checks both
  /// again when it gets there, so nothing here decides whether anything runs.
  func markSwitchedOffAhead() async {
    var off: Set<ServiceIdentifier> = []
    for id in startOrder {
      guard let registration = slots[id]?.registration else { continue }
      if await !enablementCheck(id) {
        off.insert(id)
        feed(id, .switchedOffAhead(.switchedOff))
      } else if registration.dependencies.contains(where: off.contains) {
        off.insert(id)
        feed(id, .switchedOffAhead(.dependencySwitchedOff))
      }
    }
  }

  package func stopAll() async {
    isStopped = true
    startup?.grants = []
    stopLivenessPolling()
    // Exactly the reverse of start order, which is derived from declared dependencies: a
    // service is never stopped while something that depends on it is still running.
    for id in startOrder.reversed() {
      await stop(id)
    }
  }

  // MARK: - One service

  /// Starts a service, after whatever its lane was already doing.
  ///
  /// Idempotent for a running service, and a start queued behind a stop runs after it, so
  /// `stop` then `start` from two callers is a restart, never a stop that lands mid-start.
  package func start(_ id: ServiceIdentifier) async {
    // Somebody asked for this, so whatever the poll had counted against the service is no
    // longer the current story.
    feed(id, .deliberate)
    await serialized(id) { await self.performStart(id) }
    requestHealthPublication()
  }

  /// Stops a service, after whatever its lane was already doing.
  ///
  /// The supervisor is canceled at once rather than when the lane gets round to it, so a
  /// retry loop schedules no further attempt; an attempt already in the lane finishes, and
  /// the stop runs after it against a service that is genuinely up or genuinely failed.
  package func stop(_ id: ServiceIdentifier) async {
    feed(id, .deliberate)
    slots[id]?.supervisor.cancel()
    await serialized(id) { await self.performStop(id) }
    requestHealthPublication()
  }

  /// One lane operation, not two: a second restart queued behind this one runs its stop
  /// after this one's start, so two restarts are a stop, a start, a stop and a start, in
  /// that order and never interleaved.
  package func restart(_ id: ServiceIdentifier) async {
    // A DELIBERATE restart clears the revival budget; the liveness poll's own revivals go
    // through `revive` and do not, or a service that dies once a minute would be restarted
    // for ever by a budget that reset itself every time it was spent.
    feed(id, .deliberate)
    await revive(id)
  }

  /// The restart itself, without touching the revival budget.
  func revive(_ id: ServiceIdentifier) async {
    logger.info("Restarting service", metadata: ["service": .string(id.rawValue)])
    slots[id]?.supervisor.cancel()
    await serialized(id) {
      await self.performStop(id)
      await self.performStart(id)
    }
    requestHealthPublication()
  }

  // MARK: - In the lane

  func performStart(_ id: ServiceIdentifier) async {
    guard let registration = slots[id]?.registration else { return }
    // Nothing to do for a service that already has an instance.
    guard feed(id, .startRequested).contains(.evaluateGates) else { return }

    guard let instance = await passGates(id, registration) else { return }
    let started = ContinuousClock.now
    // THE FIRST ATTEMPT IS AWAITED, not spawned.
    //
    // Spawning it would make the topological sort order task CREATION rather than actual
    // startup, so a dependent could run its `start()` before its dependency had run: the
    // exact failure the sort exists to prevent.
    switch await run(feed(id, .made(instance)), for: id) {
    case .up:
      logger.info(
        "Service started",
        metadata: [
          "service": .string(id.rawValue),
          "ms": .stringConvertible((ContinuousClock.now - started).milliseconds),
        ])
    case .retry(let attempt, _):
      // Retries move to the background so one failing service does not hold the rest of
      // startup behind its backoff, which can run to minutes.
      slots[id]?.supervisor.runIfIdle(on: self) { registry in
        await registry.supervise(id, instance, from: attempt)
      }
    case .giveUp(let error):
      slots[id]?.supervisor.runIfIdle(on: self) { registry in
        await registry.giveUp(id, instance, error: error)
      }
    case .abandoned, .nothing:
      break
    }
  }

  /// `beforeGates`, then every check a start must pass, in order, and the instance built for a
  /// start that passes them all. Nil for a start a check refused, with the refusal recorded.
  private func passGates(
    _ id: ServiceIdentifier, _ registration: Registration
  ) async -> (any Service)? {
    // Ahead of every check below, because any of them can refuse. See `Service.beforeGates`.
    let beforeGates = registration.beforeGates
    await AuditContext.acting(as: .system(component: id.rawValue)) { [host] in
      await beforeGates(host)
    }

    // A missing required permission is a normal, reportable state, not a crash and not
    // a silent no-op. `permissionsGranted` is what comes back to it.
    for permission in registration.requiredPermissions
    where await !permissionCheck(permission) {
      logger.notice(
        "Service inactive: missing permission",
        metadata: [
          "service": .string(id.rawValue),
          "permission": .string(permission.rawValue),
        ])
      // WAITING, not inactive: `permissionsGranted` starts it the moment the grant lands.
      feed(
        id,
        .refused(
          .missingPermission(missingPermissionReason(permission, in: registration.manifest))))
      return nil
    }

    // Checked BEFORE the instance is made: a service the user switched off should not
    // have its initializer run, since that is where several of them open files and
    // capture resources.
    if await !enablementCheck(id) {
      logger.debug("Service inactive: switched off", metadata: ["service": .string(id.rawValue)])
      feed(id, .refused(.switchedOff))
      return nil
    }

    // A dependency someone switched off takes its dependents with it. A tunnel published
    // for an HTTP server that is not listening is worse than no tunnel: it is an address
    // that resolves, accepts a connection, and fails.
    if let culprit = registration.dependencies.first(where: {
      slots[$0]?.machine.blocksDependents == true
    }) {
      logger.notice(
        "Service inactive: a dependency is switched off",
        metadata: [
          "service": .string(id.rawValue),
          "dependency": .string(culprit.rawValue),
        ])
      // The reason says no identifier: it reaches a screen, and `app.bluebubbles.core.http`
      // names nothing a person can act on. Whoever renders it holds the manifests and can say
      // "Needs HTTP API"; the culprit is in the log line above for anyone reading a log.
      feed(id, .refused(.dependencySwitchedOff))
      return nil
    }

    feed(id, .passedSwitches)
    let instance = registration.make(host)

    // A gated service declining is likewise normal: it is how only the configured connection
    // method starts.
    if let gated = instance as? any GatedService, await !gated.canRun() {
      logger.debug("Service inactive: gate declined", metadata: ["service": .string(id.rawValue)])
      feed(id, .refused(.declined))
      return nil
    }
    return instance
  }

  /// Why a service is not running, in the words of the permission's title and of the
  /// manifest's own reason for needing it: "needs Full Disk Access so it can read your messages
  /// to build the search index". This reaches a screen, so it names nothing a person cannot
  /// recognize.
  private func missingPermissionReason(
    _ permission: PermissionID, in manifest: ServiceManifest
  ) -> ServiceHealth.Reason {
    let title = permissionTitle(permission)
    guard let purpose = manifest.permissions.first(where: { $0.id == permission })?.purpose
    else { return .custom("needs \(title)") }
    return .custom("needs \(title) \(purpose)")
  }

  func performStop(_ id: ServiceIdentifier) async {
    for effect in feed(id, .stopRequested) {
      switch effect {
      case .cancelRetry:
        slots[id]?.supervisor.cancel()
      case .stopInstance(let instance):
        await AuditContext.acting(as: .system(component: id.rawValue)) { await instance.stop() }
        logger.debug("Service stopped", metadata: ["service": .string(id.rawValue)])
        feed(id, .stopReturned(instance))
      default:
        break
      }
    }
  }

  // MARK: - An attempt

  /// What an attempt came to, as far as anything outside the lane is concerned.
  enum AttemptResult: Sendable {
    /// `start()` returned.
    case up
    /// A start that threw `CancellationError`, undone and dropped.
    case abandoned
    /// A start that threw, undone; the policy allows `attempt`.
    case retry(attempt: Int, error: any Error)
    /// A start that threw, undone; the policy has run out.
    case giveUp(error: any Error)
    /// Nothing was attempted: a stop or a restart moved the service on first.
    case nothing
  }

  /// Carries out the effects of starting an instance, in the lane: each attempt's `start()`,
  /// the `stop()` that undoes one that threw, and the events each comes to, until the machine
  /// asks for nothing more here.
  ///
  /// **A start that throws is stopped before anything else happens to it.** A start that fails
  /// part-way has already done part of its work: bound a socket, attached a pump, published a
  /// client. Retrying `start()` on top of that leaks each attempt's share, and a service given
  /// up on would hold its share until the server stopped. `Service.start()` states this call
  /// as part of the contract, so no service has to learn it again.
  ///
  /// **A start that throws `CancellationError` is undone and dropped, with no retry.** A
  /// cancellation is a decision that this start should not finish. Left registered, the
  /// instance would never be stopped, read as up (its health is its own), make a later `start`
  /// a no-op and be handed every settings change. The `stop()` that undoes it runs to the end
  /// however the start was canceled, because the lane's task is one nothing cancels.
  private func run(_ effects: [Machine.Effect], for id: ServiceIdentifier) async -> AttemptResult {
    guard !effects.isEmpty else { return .nothing }
    // The machine has just moved to starting.
    requestHealthPublication()
    var pending = effects
    var failure: (any Error)?
    var result = AttemptResult.nothing
    while !pending.isEmpty {
      let effect = pending.removeFirst()
      switch effect {
      case .askPermissionsAgain:
        await askPermissionsAgain(for: id)
      case .runStart(let instance, _):
        do {
          // As the service, so a setting it writes while starting is recorded against it
          // rather than against the person who happened to press Start. A task the service
          // spawns here inherits the same actor. See `AuditContext`.
          try await AuditContext.acting(as: .system(component: id.rawValue)) {
            try await instance.start()
          }
          feed(id, .startReturned(instance))
          result = .up
        } catch is CancellationError {
          pending += feed(id, .startThrew(instance, canceled: true))
          result = .abandoned
        } catch {
          failure = error
          pending += feed(id, .startThrew(instance, canceled: false))
        }
      case .undoStart(let instance):
        await AuditContext.acting(as: .system(component: id.rawValue)) { await instance.stop() }
        let next = feed(id, .undone(instance))
        if case .abandoned = result {
          logger.info("Service start canceled", metadata: ["service": .string(id.rawValue)])
        }
        pending += next
      case .superviseRetry(_, let attempt):
        if let failure { result = .retry(attempt: attempt, error: failure) }
      case .giveUp:
        if let failure { result = .giveUp(error: failure) }
      case .evaluateGates, .cancelRetry, .stopInstance, .revive, .livenessExhausted:
        break
      }
    }
    requestHealthPublication()
    return result
  }

  /// Asks a retry's permissions again, for what asking does rather than for the answer.
  ///
  /// A retry reuses its instance and skips the checks, so without this the one thing that
  /// could change the outcome never runs: the composition's gate opens `chat.db` when it asks
  /// about Full Disk Access, and a database that would not open at the first attempt would
  /// never be tried again until something else started. The answer is not acted on: a
  /// permission lost since the last attempt fails the attempt as any other cause does, and the
  /// budget ends it.
  private func askPermissionsAgain(for id: ServiceIdentifier) async {
    for permission in slots[id]?.registration.requiredPermissions ?? [] {
      _ = await permissionCheck(permission)
    }
  }

  // MARK: - Supervision

  /// Retries a start that threw, under its restart policy, from attempt `first`.
  ///
  /// Retries with backoff and gives up when the machine says the policy is out; a failing
  /// service never takes the application down with it. Each attempt runs through the service's
  /// lane, like the first, because a retry outside it could overlap a `stop`. A stop or restart
  /// cancels this, which ends the wait; an attempt already in the lane finishes, and one the
  /// stop has overtaken finds the service moved on and does nothing.
  private func supervise(_ id: ServiceIdentifier, _ instance: any Service, from first: Int) async {
    guard let policy = slots[id]?.machine.policy else { return }
    do {
      let last = try await clock.retry(policy.retrySchedule, previousFailures: first - 1) {
        _ -> AttemptResult in
        // A cancel that landed after the wait ended has still ended the supervision.
        guard !Task.isCancelled else { return .nothing }
        let result = await serialized(id) {
          await self.run(self.feed(id, .retryDue(instance)), for: id)
        }
        if case .retry(let next, let error) = result {
          logger.warning(
            "Service failed; retrying",
            metadata: [
              "service": .string(id.rawValue),
              "attempt": .stringConvertible(next - 1),
              "error": .string(String(describing: error)),
            ])
        }
        return result
      } until: { result in
        if case .retry = result { return false }
        return true
      }
      if case .giveUp(let error) = last {
        await giveUp(id, instance, error: error)
      }
    } catch {
      // The only throw is the wait's cancellation: a stop or a restart took the service, and
      // the operation it queued in the lane is what moves the service on.
      return
    }
  }

  /// Logs a permanent failure, drops the instance and raises it.
  ///
  /// The instance, already stopped when its last start was undone, is dropped only if it is
  /// still the one being given up on: a stop that ran in the meantime has already moved the
  /// service on, and that is checked again after reading its health, which suspends.
  private func giveUp(_ id: ServiceIdentifier, _ instance: any Service, error: any Error) async {
    guard case .givingUp(let current)? = slots[id]?.machine.phase, current === instance else {
      return
    }
    // The service's own account where it gives one, since that is written for the row it
    // appears in; the error's sentence otherwise.
    let reason: ServiceHealth.Reason =
      if case .failed(let reason) = await instance.health {
        reason
      } else {
        .custom(DiagnosticText.sentence(for: error))
      }
    // Re-check after reading health: a stop or restart that landed while `instance.health`
    // awaited has already moved the service on, so do not log or alert for the replaced one.
    guard case .givingUp(let stillCurrent)? = slots[id]?.machine.phase, stillCurrent === instance
    else { return }
    feed(id, .gaveUp(instance, reason: reason))
    let policy = slots[id]?.machine.policy ?? .never
    logger.error(
      policy.forbidsRestart
        ? "Service failed and its policy forbids restarting"
        : "Service failed permanently",
      metadata: [
        "service": .string(id.rawValue),
        "error": .string(String(describing: error)),
      ])
    await onAlert(id, error)
    requestHealthPublication()
  }
}

extension Clock where Duration == Swift.Duration {
  /// `retrying` on this clock.
  ///
  /// A method rather than a call so it can be reached through the `any Clock<Duration>` the
  /// registry stores: calling a method opens the existential, and passing it to `retrying`'s
  /// generic `clock:` does not compile.
  fileprivate func retry<T>(
    _ schedule: RetrySchedule,
    previousFailures: Int,
    isolation: isolated (any Actor)? = #isolation,
    _ attempt: (_ number: Int) async throws -> T,
    until isDone: (T) -> Bool
  ) async throws -> T {
    try await retrying(
      schedule, previousFailures: previousFailures, clock: self, isolation: isolation, attempt,
      until: isDone)
  }
}
