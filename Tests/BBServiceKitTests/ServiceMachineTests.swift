//  ServiceMachineTests
//  Every phase against every event, and the interleavings that once cost a service its
//  instance, as lines of events.
//
//  The machine is pure, so each of these is exact: no clock, no task, no service. The table in
//  `transitions` is the specification, written out by hand: every pair it lists does what it
//  says, and every pair it does not list must change nothing and ask for nothing. Each pair is
//  run twice, holding dependents off and not, so a transition that touches that flag when it
//  should not is caught as well as one that forgets to.

import Testing

@testable import BBServiceKit

/// A stand-in for a service instance: the machine compares instances by identity only.
private final class Probe: Sendable, CustomStringConvertible {
  let description: String
  init(_ name: String) { description = name }
}

private typealias Machine = ServiceMachine<Probe>

/// The instance the phases below hold, and another that never was the registry's.
private let held = Probe("held")
private let other = Probe("other")
private let policy = RestartPolicy.backoff(base: .seconds(1), max: .seconds(1), attempts: 3)

extension ServiceMachine {
  /// A machine already in `phase`.
  fileprivate init(_ phase: Phase, blocksDependents: Bool = false, policy: RestartPolicy) {
    self.init(policy: policy, phase: phase, blocksDependents: blocksDependents)
  }
}

@Suite("Service state machine")
struct ServiceMachineTests {

  // MARK: - The whole table

  private static let idle: [Machine.Phase] = [
    .queued, .stopped, .off(.switchedOff), .off(.dependencySwitchedOff),
    .awaitingPermission("needs a permission"), .declined, .gaveUp("it broke"),
  ]

  private static let holding: [Machine.Phase] = [
    .starting(held, attempt: 1), .starting(held, attempt: 3),
    .undoing(held, attempt: 1, canceled: false), .undoing(held, attempt: 3, canceled: false),
    .undoing(held, attempt: 2, canceled: true),
    .running(held), .awaitingRetry(held, attempt: 2), .givingUp(held), .stopping(held),
  ]

  private static let phases = idle + holding

  private static let events: [Machine.Event] = [
    .switchedOffAhead(.switchedOff), .switchedOffAhead(.dependencySwitchedOff),
    .switchedOff(.switchedOff), .switchedOff(.dependencySwitchedOff),
    .unblocked, .deliberate, .startRequested,
    .refused(.missingPermission("needs another")), .refused(.switchedOff),
    .refused(.dependencySwitchedOff), .refused(.declined), .passedSwitches,
    .made(other),
    .startReturned(held), .startReturned(other),
    .startThrew(held, canceled: false), .startThrew(held, canceled: true),
    .startThrew(other, canceled: false),
    .undone(held), .undone(other),
    .retryDue(held), .retryDue(other),
    .gaveUp(held, reason: "out of attempts"), .gaveUp(other, reason: "out of attempts"),
    .stopRequested, .stopReturned(held), .stopReturned(other),
    .foundDead(held), .foundDead(other),
  ]

  /// What happens to the flag that holds dependents off.
  private enum Blocks { case unchanged, set, cleared }

  private struct Transition {
    let next: Machine.Phase
    var effects: [Machine.Effect] = []
    var blocks: Blocks = .unchanged
  }

  /// The specification: every pair that changes something or asks for something.
  private static func transitions(
    from phase: Machine.Phase, on event: Machine.Event
  ) -> Transition? {
    let isIdle = idle.contains(phase)
    switch event {
    case .switchedOffAhead(let off):
      return isIdle ? Transition(next: .off(off)) : nil
    case .switchedOff(let off):
      return Transition(next: isIdle ? .off(off) : phase, blocks: .set)
    case .unblocked:
      return Transition(next: phase, blocks: .cleared)
    case .startRequested:
      guard isIdle else { return nil }
      let next: Machine.Phase = if case .gaveUp = phase { .queued } else { phase }
      return Transition(next: next, effects: [.evaluateGates])
    case .refused(.missingPermission(let reason)):
      return isIdle ? Transition(next: .awaitingPermission(reason)) : nil
    case .refused(.switchedOff):
      return isIdle ? Transition(next: .off(.switchedOff), blocks: .set) : nil
    case .refused(.dependencySwitchedOff):
      return isIdle ? Transition(next: .off(.dependencySwitchedOff), blocks: .set) : nil
    case .refused(.declined):
      return isIdle ? Transition(next: .declined) : nil
    case .passedSwitches:
      return isIdle ? Transition(next: phase, blocks: .cleared) : nil
    case .made(let made):
      return isIdle
        ? Transition(next: .starting(made, attempt: 1), effects: [.runStart(made, attempt: 1)])
        : nil
    case .stopRequested:
      switch phase {
      case .running, .awaitingRetry, .givingUp:
        return Transition(next: .stopping(held), effects: [.cancelRetry, .stopInstance(held)])
      case .queued, .gaveUp:
        return Transition(next: .stopped, effects: [.cancelRetry])
      default:
        return Transition(next: phase, effects: [.cancelRetry])
      }
    default:
      break
    }
    // The events that name an instance, and only for the one every holding phase holds: the
    // same event naming `other` is in no row, so it must change nothing.
    switch (phase, event) {
    case (.starting, .startReturned(let named)) where named === held:
      return Transition(next: .running(held))
    case (.starting(_, let attempt), .startThrew(let named, let canceled)) where named === held:
      return Transition(
        next: .undoing(held, attempt: attempt, canceled: canceled), effects: [.undoStart(held)])
    case (.undoing(_, _, true), .undone(let named)) where named === held:
      return Transition(next: .stopped)
    case (.undoing(_, 1, false), .undone(let named)) where named === held:
      return Transition(
        next: .awaitingRetry(held, attempt: 2), effects: [.superviseRetry(held, attempt: 2)])
    case (.undoing(_, 3, false), .undone(let named)) where named === held:
      return Transition(next: .givingUp(held), effects: [.giveUp(held)])
    case (.awaitingRetry(_, 2), .retryDue(let named)) where named === held:
      return Transition(
        next: .starting(held, attempt: 2),
        effects: [.askPermissionsAgain, .runStart(held, attempt: 2)])
    case (.givingUp, .gaveUp(let named, let reason)) where named === held:
      return Transition(next: .gaveUp(reason))
    case (.stopping, .stopReturned(let named)) where named === held:
      return Transition(next: .stopped)
    case (.running, .foundDead(let named)) where named === held:
      return Transition(next: .running(held), effects: [.revive])
    default:
      return nil
    }
  }

  @Test("Every phase against every event does what the table says, and nothing else")
  func everyPhaseAgainstEveryEvent() {
    var pairs = 0
    for phase in Self.phases {
      for event in Self.events {
        for blocking in [false, true] {
          var machine = Machine(phase, blocksDependents: blocking, policy: policy)
          let effects = machine.handle(event)
          let expected = Self.transitions(from: phase, on: event) ?? Transition(next: phase)
          let blocks =
            switch expected.blocks {
            case .unchanged: blocking
            case .set: true
            case .cleared: false
            }
          let context = "\(phase) on \(event), holding dependents off: \(blocking)"
          #expect(machine.phase == expected.next, "phase after \(context)")
          #expect(effects == expected.effects, "effects of \(context)")
          #expect(machine.blocksDependents == blocks, "dependents after \(context)")
          pairs += 1
        }
      }
    }
    #expect(pairs == Self.phases.count * Self.events.count * 2)
  }

  @Test("An instance is held in exactly the phases that say there is one")
  func instanceFollowsThePhase() {
    for phase in Self.idle {
      #expect(Machine(phase, policy: policy).instance == nil, "\(phase)")
    }
    for phase in Self.holding {
      let holdsExpected = Machine(phase, policy: policy).instance === held
      #expect(holdsExpected, "\(phase)")
    }
  }

  // MARK: - What a screen is told

  @Test("A service with no instance reports the registry's own sentence, as a named reason")
  func reports() {
    let expected: [(Machine.Phase, ServiceHealth)] = [
      (.queued, .waiting(reason: .notStarted, on: .queued)),
      (.stopped, .inactive(reason: .notStarted)),
      (.off(.switchedOff), .inactive(reason: .switchedOff)),
      (.off(.dependencySwitchedOff), .inactive(reason: .dependencySwitchedOff)),
      (.awaitingPermission("needs it"), .waiting(reason: "needs it", on: .permission)),
      (.declined, .inactive(reason: .disabledByConfiguration)),
      (.gaveUp("it broke"), .failed(reason: "it broke")),
      (.starting(held, attempt: 1), .starting),
      (.undoing(held, attempt: 1, canceled: false), .starting),
    ]
    for (phase, health) in expected {
      guard case .health(let reported) = Machine(phase, policy: policy).report else {
        Issue.record("\(phase) asks its instance")
        continue
      }
      #expect(reported == health, "\(phase)")
    }
    for phase: Machine.Phase in [
      .running(held), .awaitingRetry(held, attempt: 2), .givingUp(held), .stopping(held),
    ] {
      guard case .instance(let asked) = Machine(phase, policy: policy).report else {
        Issue.record("\(phase) does not ask its instance")
        continue
      }
      let askedHeld = asked === held
      #expect(askedHeld)
    }
  }

  // MARK: - Lines of events

  @Test("A start canceled part-way is undone, dropped and not retried")
  func canceledStart() {
    var machine = Machine(policy: policy)
    #expect(machine.handle(.startRequested) == [.evaluateGates])
    #expect(machine.handle(.made(held)) == [.runStart(held, attempt: 1)])
    #expect(machine.handle(.startThrew(held, canceled: true)) == [.undoStart(held)])
    #expect(machine.phase == .undoing(held, attempt: 1, canceled: true))
    #expect(machine.handle(.undone(held)) == [])
    #expect(machine.phase == .stopped)
    #expect(machine.instance == nil)
    // Not stranded: the next start builds a fresh instance.
    #expect(machine.handle(.startRequested) == [.evaluateGates])
  }

  @Test("A start that keeps throwing is retried until the policy runs out, then given up")
  func retriesThenGivesUp() {
    var machine = Machine(policy: policy)
    _ = machine.handle(.startRequested)
    _ = machine.handle(.made(held))
    var supervised: [Int] = []
    for attempt in 1...3 {
      #expect(machine.phase == .starting(held, attempt: attempt))
      #expect(machine.handle(.startThrew(held, canceled: false)) == [.undoStart(held)])
      let effects = machine.handle(.undone(held))
      if case .superviseRetry(_, let next)? = effects.first {
        supervised.append(next)
        #expect(machine.handle(.retryDue(held)).last == .runStart(held, attempt: next))
      }
    }
    #expect(supervised == [2, 3])
    #expect(machine.phase == .givingUp(held))
    #expect(machine.handle(.gaveUp(held, reason: "it broke")) == [])
    #expect(machine.phase == .gaveUp("it broke"))
    // A later start tries again, reading as queued until its checks answer.
    #expect(machine.handle(.startRequested) == [.evaluateGates])
    #expect(machine.phase == .queued)
  }

  @Test("A policy that forbids restarting gives up on the first failure")
  func neverRestarts() {
    var machine = Machine(policy: .never)
    _ = machine.handle(.startRequested)
    _ = machine.handle(.made(held))
    _ = machine.handle(.startThrew(held, canceled: false))
    #expect(machine.handle(.undone(held)) == [.giveUp(held)])
  }

  @Test("A stop that lands while the registry gives up wins, and the give-up changes nothing")
  func stopDuringGiveUp() {
    var machine = Machine(.givingUp(held), policy: policy)
    #expect(machine.handle(.stopRequested) == [.cancelRetry, .stopInstance(held)])
    #expect(machine.handle(.stopReturned(held)) == [])
    #expect(machine.handle(.gaveUp(held, reason: "late")) == [])
    #expect(machine.phase == .stopped)
  }

  @Test("A report from an attempt a restart replaced changes nothing")
  func staleReportsAreIgnored() {
    var machine = Machine(.running(held), policy: policy)
    _ = machine.handle(.stopRequested)
    _ = machine.handle(.stopReturned(held))
    _ = machine.handle(.startRequested)
    _ = machine.handle(.made(other))
    for stale: Machine.Event in [
      .startReturned(held), .startThrew(held, canceled: false), .undone(held), .retryDue(held),
      .gaveUp(held, reason: "late"), .stopReturned(held), .foundDead(held),
    ] {
      #expect(machine.handle(stale) == [], "\(stale)")
      #expect(machine.phase == .starting(other, attempt: 1), "\(stale)")
    }
  }

  @Test("The liveness poll revives a service three times, and a deliberate start resets that")
  func revivalBudget() {
    var machine = Machine(.running(held), policy: policy)
    for count in 1...ServiceLiveness.maximumRevivals {
      #expect(machine.handle(.foundDead(held)) == [.revive])
      #expect(machine.revivals == count)
    }
    #expect(machine.handle(.foundDead(held)) == [.livenessExhausted])
    #expect(machine.handle(.foundDead(held)) == [])
    #expect(machine.revivals == ServiceLiveness.maximumRevivals)
    _ = machine.handle(.deliberate)
    #expect(machine.revivals == 0)
    #expect(machine.handle(.foundDead(held)) == [.revive])
  }

  /// Why `blocksDependents` is not derived from the phase: the two move at different moments.
  @Test("A switched-off service refused for a permission still holds its dependents off")
  func blockingIsNotThePhase() {
    var machine = Machine(policy: policy)
    _ = machine.handle(.switchedOff(.switchedOff))
    _ = machine.handle(.startRequested)
    _ = machine.handle(.refused(.missingPermission("needs it")))
    #expect(machine.phase == .awaitingPermission("needs it"))
    #expect(machine.blocksDependents)

    // And the startup pass names the reason without holding anything off.
    var ahead = Machine(policy: policy)
    _ = ahead.handle(.switchedOffAhead(.switchedOff))
    #expect(ahead.phase == .off(.switchedOff))
    #expect(!ahead.blocksDependents)
  }
}

// MARK: - The typed reason

@Suite("Health reasons")
struct HealthReasonTests {

  /// The words are what every screen shows, so they are pinned: a change here is a change a
  /// person sees.
  @Test("Each named reason reads as it always has")
  func sentences() {
    #expect(ServiceHealth.Reason.notStarted.sentence == "not started")
    #expect(ServiceHealth.Reason.notConnected.sentence == "not connected")
    #expect(ServiceHealth.Reason.disabledByConfiguration.sentence == "not set up")
    #expect(ServiceHealth.Reason.switchedOff.sentence == "switched off")
    #expect(
      ServiceHealth.Reason.dependencySwitchedOff.sentence
        == "a service it depends on is switched off")
    #expect("\(ServiceHealth.Reason.custom("its own words"))" == "its own words")
  }

  @Test("Routine is decided by the case, never by the words")
  func routineIsTheCase() {
    #expect(ServiceHealth.inactive(reason: .notStarted).isRoutine)
    #expect(ServiceHealth.failed(reason: .notConnected).isRoutine)
    #expect(ServiceHealth.waiting(reason: .disabledByConfiguration, on: .person).isRoutine)
    #expect(!ServiceHealth.inactive(reason: .switchedOff).isRoutine)
    #expect(!ServiceHealth.inactive(reason: .dependencySwitchedOff).isRoutine)
    // The same words, as a service's own sentence, are not bookkeeping.
    #expect(!ServiceHealth.inactive(reason: .custom("not started")).isRoutine)
    #expect(!ServiceHealth.running.isRoutine)
  }
}
