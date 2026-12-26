//  ServiceMachine
//  Where one registered service is in its lifecycle, and what each thing that happens to it
//  does next, as a pure state machine.
//
//  A service's lifecycle is a handful of facts that must agree: whether an instance exists,
//  whether its `start()` is in flight, whether a restart policy is waiting to try again, why it
//  is not running, whether it holds its dependents off, how many times the liveness poll has
//  revived it. Held as separate collections, each written from several files, they could
//  disagree: a canceled start left an instance registered that nothing would stop, and a
//  service given up on stayed in the instance table, so a later start was a no-op on it. Here
//  they are one value, so a combination that cannot happen cannot be written.
//
//  The function is pure (no clock, no task, no service call), so an interleaving is a line of
//  events in a test rather than a race to reproduce. `ServiceRegistry` is the adapter: it turns
//  what happens (a start requested, a gate answered, a start returned or threw, a stop) into
//  events, and carries out the effects (run a start, undo one, hand a retry to the supervisor,
//  give up). Every event that names an instance is ignored unless the service is still on that
//  instance, so a report from an attempt that a stop or a restart has since replaced changes
//  nothing.

/// One registered service's lifecycle state, and the decision for each event.
///
/// Generic over the instance so the transitions can be tested with a plain object standing in
/// for a service; the registry holds `any Service`. An instance is a reference, compared by
/// identity (`sameInstance`).
struct ServiceMachine<Instance: Sendable>: Sendable {

  enum OffReason: Sendable, Equatable {
    /// Its own switch.
    case switchedOff
    /// The switch of a service it depends on, directly or through another.
    case dependencySwitchedOff

    var reason: ServiceHealth.Reason {
      switch self {
      case .switchedOff: .switchedOff
      case .dependencySwitchedOff: .dependencySwitchedOff
      }
    }
  }

  enum Phase: Sendable {
    /// Registered, and no start has reached it yet.
    case queued
    /// Stopped, or a start that was canceled part-way and abandoned.
    case stopped
    /// Switched off, or behind a dependency that is.
    case off(OffReason)
    /// A required permission is missing; a grant starts it.
    case awaitingPermission(ServiceHealth.Reason)
    /// Its gate (`GatedService.canRun`) declined.
    case declined
    /// Its restart policy ran out. The reason is what it last said about itself, or the
    /// error's sentence.
    case gaveUp(ServiceHealth.Reason)
    /// `start()` is in flight, attempt `attempt` (1 is the start itself, the rest are retries).
    case starting(Instance, attempt: Int)
    /// A start threw and its `stop()` is undoing it. Reported as starting, because the attempt
    /// has not finished until it is undone.
    case undoing(Instance, attempt: Int, canceled: Bool)
    /// `start()` returned.
    case running(Instance)
    /// A start threw, was undone, and the policy allows attempt `attempt`: the supervisor is
    /// waiting out the backoff before it. The instance is kept, because the retry reuses it.
    case awaitingRetry(Instance, attempt: Int)
    /// The policy ran out and the registry is reading the instance's last account of itself
    /// before dropping it.
    case givingUp(Instance)
    /// `stop()` is in flight.
    case stopping(Instance)
  }

  /// Why a start went no further than its checks.
  enum Refusal: Sendable, Equatable {
    case missingPermission(ServiceHealth.Reason)
    case switchedOff
    case dependencySwitchedOff
    case declined
  }

  enum Event: Sendable {
    /// `startAll` found it switched off, or behind a dependency that is, before starting
    /// anything. Records the reason so the first snapshot says so; holds nothing off, because
    /// the start that reaches it checks again.
    case switchedOffAhead(OffReason)
    /// A switch turned it off and, if it was running, it has been stopped.
    case switchedOff(OffReason)
    /// Its switch and its dependencies' are on again, ahead of the start that follows.
    case unblocked
    /// Somebody started, stopped or restarted it on purpose: the revival budget is fresh.
    case deliberate
    /// A start reached it in its lane.
    case startRequested
    /// One of the start's checks refused.
    case refused(Refusal)
    /// The permission, enablement and dependency checks passed; the gate is next.
    case passedSwitches
    /// The gate passed and this instance is about to be started.
    case made(Instance)
    case startReturned(Instance)
    case startThrew(Instance, canceled: Bool)
    /// The `stop()` undoing a start that threw has returned.
    case undone(Instance)
    /// The supervisor's backoff is over and the next attempt has its lane.
    case retryDue(Instance)
    /// The instance's last account of itself has been read.
    case gaveUp(Instance, reason: ServiceHealth.Reason)
    /// A stop reached it in its lane.
    case stopRequested
    case stopReturned(Instance)
    /// The liveness poll found this instance's own work ended.
    case foundDead(Instance)
    /// The liveness exhaustion alert was already raised right after the final revival failed.
    case livenessAlertRaised
  }

  enum Effect: Sendable {
    /// Run `beforeGates`, then the permission, enablement, dependency and gate checks.
    case evaluateGates
    /// Ask the required permissions again, for what asking does: a retry reuses its instance
    /// and skips the checks, and asking about Full Disk Access is what opens the database.
    case askPermissionsAgain
    case runStart(Instance, attempt: Int)
    /// Stop an instance whose start threw, before anything else happens to it.
    case undoStart(Instance)
    /// Wait out the backoff before `attempt`, then try again in the lane.
    case superviseRetry(Instance, attempt: Int)
    /// Read the instance's health for the reason, drop it, and raise the alert.
    case giveUp(Instance)
    /// End any wait for a retry, so no further attempt is scheduled.
    case cancelRetry
    case stopInstance(Instance)
    /// Stop and start it again, without touching the revival budget.
    case revive
    /// The revival budget is spent and the service died again; alert once.
    case livenessExhausted
  }

  /// What `health()` reports for the service.
  enum Report {
    case health(ServiceHealth)
    /// What the instance says about itself.
    case instance(Instance)
  }

  private(set) var phase: Phase = .queued
  /// Whether it holds its dependents off: it is switched off, or behind a dependency that is.
  ///
  /// Kept beside the phase rather than read from it, because it changes at different moments:
  /// a switched-off service whose start is then refused for a missing permission reads as
  /// awaiting the permission and still holds its dependents off, and `switchedOffAhead`
  /// records the reason without holding anything off.
  private(set) var blocksDependents = false
  /// Times the liveness poll has revived it since it was last started or stopped on purpose.
  private(set) var revivals = 0
  /// Whether `ServiceLivenessError` has already been raised for this exhaustion cycle.
  private(set) var livenessAlerted = false
  var policy: RestartPolicy

  /// A machine for a service just registered; the other parameters place one mid-lifecycle,
  /// for the tests.
  init(
    policy: RestartPolicy, phase: Phase = .queued, blocksDependents: Bool = false,
    revivals: Int = 0
  ) {
    self.policy = policy
    self.phase = phase
    self.blocksDependents = blocksDependents
    self.revivals = revivals
  }

  /// The instance the registry holds, in every phase that has one.
  var instance: Instance? {
    switch phase {
    case .starting(let instance, _), .undoing(let instance, _, _), .running(let instance),
      .awaitingRetry(let instance, _), .givingUp(let instance), .stopping(let instance):
      instance
    case .queued, .stopped, .off, .awaitingPermission, .declined, .gaveUp:
      nil
    }
  }

  /// Whether a start is in flight: the attempt itself, or the stop that undoes one that threw.
  var isStarting: Bool {
    switch phase {
    case .starting, .undoing: true
    default: false
    }
  }

  /// Whether the phase exists only while a lifecycle operation is running in the lane.
  var isMidOperation: Bool {
    switch phase {
    case .starting, .undoing, .stopping: true
    default: false
    }
  }

  var report: Report {
    switch phase {
    case .queued: .health(.waiting(reason: .notStarted, on: .queued))
    case .stopped: .health(.inactive(reason: .notStarted))
    case .off(let off): .health(.inactive(reason: off.reason))
    case .awaitingPermission(let reason): .health(.waiting(reason: reason, on: .permission))
    case .declined: .health(.inactive(reason: .disabledByConfiguration))
    case .gaveUp(let reason): .health(.failed(reason: reason))
    case .starting, .undoing: .health(.starting)
    case .running(let instance), .awaitingRetry(let instance, _), .givingUp(let instance),
      .stopping(let instance):
      .instance(instance)
    }
  }

  mutating func handle(_ event: Event) -> [Effect] {
    switch event {
    case .switchedOffAhead(let off):
      if instance == nil { phase = .off(off) }
      return []

    case .switchedOff(let off):
      blocksDependents = true
      if instance == nil { phase = .off(off) }
      return []

    case .unblocked:
      blocksDependents = false
      return []

    case .deliberate:
      revivals = 0
      livenessAlerted = false
      return []

    case .startRequested:
      // Idempotent for a service that has an instance, whatever it is doing with it.
      guard instance == nil else { return [] }
      // A start after giving up is a fresh one; until its checks answer, it is queued.
      if case .gaveUp = phase { phase = .queued }
      return [.evaluateGates]

    case .refused(let refusal):
      guard instance == nil else { return [] }
      switch refusal {
      case .missingPermission(let reason):
        phase = .awaitingPermission(reason)
      case .switchedOff:
        phase = .off(.switchedOff)
        blocksDependents = true
      case .dependencySwitchedOff:
        phase = .off(.dependencySwitchedOff)
        blocksDependents = true
      case .declined:
        phase = .declined
      }
      return []

    case .passedSwitches:
      guard instance == nil else { return [] }
      blocksDependents = false
      return []

    case .made(let made):
      guard instance == nil else { return [] }
      phase = .starting(made, attempt: 1)
      return [.runStart(made, attempt: 1)]

    case .startReturned(let started):
      guard case .starting(let current, _) = phase, sameInstance(current, started) else {
        return []
      }
      phase = .running(started)
      return []

    case .startThrew(let failed, let canceled):
      guard case .starting(let current, let attempt) = phase, sameInstance(current, failed) else {
        return []
      }
      phase = .undoing(failed, attempt: attempt, canceled: canceled)
      return [.undoStart(failed)]

    case .undone(let undone):
      guard case .undoing(let current, let attempt, let canceled) = phase,
        sameInstance(current, undone)
      else { return [] }
      // A cancellation is a decision that this start should not finish: no retry, and the
      // instance is dropped.
      if canceled {
        phase = .stopped
        return []
      }
      let next = attempt + 1
      guard policy.permits(attempt: next) else {
        phase = .givingUp(undone)
        return [.giveUp(undone)]
      }
      phase = .awaitingRetry(undone, attempt: next)
      return [.superviseRetry(undone, attempt: next)]

    case .retryDue(let retried):
      guard case .awaitingRetry(let current, let attempt) = phase, sameInstance(current, retried)
      else {
        return []
      }
      phase = .starting(retried, attempt: attempt)
      return [.askPermissionsAgain, .runStart(retried, attempt: attempt)]

    case .gaveUp(let abandoned, let reason):
      // Only while it is still the one being given up on: a stop that ran in the meantime has
      // already dropped it, and says it is stopped.
      guard case .givingUp(let current) = phase, sameInstance(current, abandoned) else { return [] }
      phase = .gaveUp(reason)
      return []

    case .stopRequested:
      switch phase {
      case .running(let current), .awaitingRetry(let current, _), .givingUp(let current):
        phase = .stopping(current)
        return [.cancelRetry, .stopInstance(current)]
      // Stopped, not queued: queued says the registry has not reached it YET, which is true
      // during a start and false after a stop. A reason it was off for stays.
      case .queued, .gaveUp:
        phase = .stopped
        return [.cancelRetry]
      case .stopped, .off, .awaitingPermission, .declined:
        return [.cancelRetry]
      // Each of these is an operation in the lane, which a stop waits behind, so a stop never
      // finds one.
      case .starting, .undoing, .stopping:
        return [.cancelRetry]
      }

    case .stopReturned(let stopped):
      guard case .stopping(let current) = phase, sameInstance(current, stopped) else { return [] }
      phase = .stopped
      return []

    case .foundDead(let dead):
      return handleFoundDead(dead)

    case .livenessAlertRaised:
      livenessAlerted = true
      return []
    }
  }

  private mutating func handleFoundDead(_ dead: Instance) -> [Effect] {
    guard case .running(let current) = phase, sameInstance(current, dead) else { return [] }
    if revivals < ServiceLiveness.maximumRevivals {
      revivals += 1
      return [.revive]
    }
    guard !livenessAlerted else { return [] }
    livenessAlerted = true
    return [.livenessExhausted]
  }
}

// MARK: - Equality, by instance identity

extension ServiceMachine.Phase: Equatable {
  static func == (lhs: Self, rhs: Self) -> Bool {
    switch (lhs, rhs) {
    case (.queued, .queued), (.stopped, .stopped), (.declined, .declined): true
    case (.off(let l), .off(let r)): l == r
    case (.awaitingPermission(let l), .awaitingPermission(let r)): l == r
    case (.gaveUp(let l), .gaveUp(let r)): l == r
    case (.starting(let l, let ln), .starting(let r, let rn)): sameInstance(l, r) && ln == rn
    case (.undoing(let l, let ln, let lc), .undoing(let r, let rn, let rc)):
      sameInstance(l, r) && ln == rn && lc == rc
    case (.running(let l), .running(let r)): sameInstance(l, r)
    case (.awaitingRetry(let l, let ln), .awaitingRetry(let r, let rn)):
      sameInstance(l, r) && ln == rn
    case (.givingUp(let l), .givingUp(let r)): sameInstance(l, r)
    case (.stopping(let l), .stopping(let r)): sameInstance(l, r)
    default: false
    }
  }
}

extension ServiceMachine.Effect: Equatable {
  static func == (lhs: Self, rhs: Self) -> Bool {
    switch (lhs, rhs) {
    case (.evaluateGates, .evaluateGates), (.askPermissionsAgain, .askPermissionsAgain),
      (.cancelRetry, .cancelRetry), (.revive, .revive), (.livenessExhausted, .livenessExhausted):
      true
    case (.runStart(let l, let ln), .runStart(let r, let rn)): sameInstance(l, r) && ln == rn
    case (.undoStart(let l), .undoStart(let r)): sameInstance(l, r)
    case (.superviseRetry(let l, let ln), .superviseRetry(let r, let rn)):
      sameInstance(l, r) && ln == rn
    case (.giveUp(let l), .giveUp(let r)): sameInstance(l, r)
    case (.stopInstance(let l), .stopInstance(let r)): sameInstance(l, r)
    default: false
    }
  }
}

/// Whether two instances are the same object. An instance is a service, which is an actor, so
/// this is identity.
private func sameInstance<Instance>(_ lhs: Instance, _ rhs: Instance) -> Bool {
  (lhs as AnyObject) === (rhs as AnyObject)
}
