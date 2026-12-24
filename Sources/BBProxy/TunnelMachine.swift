//  TunnelMachine
//  What one connection method is doing, and what it does next, as a pure state machine.
//
//  A connection method fails in more ways than one: its program is missing, its provider
//  refuses, the tunnel it opened drops, its session expires, the network goes away and comes
//  back, its program is replaced. Answered each by its own retry loop with its own pacing (a
//  registry restart policy, a start retry, a daemon reconnect, a session-refresh retry, a
//  network-return restart), nothing makes them agree: a network-return restart tears down a
//  reconnect the daemon is already running, a replaced program starts the method beside a
//  retry in flight, and two of them raise the "has stopped" notice.
//
//  So every one of those is an EVENT here, and one function decides what each does in each
//  state. It is pure (no clock, no task, no provider) so an interleaving that once caused a bug
//  is a line of events in a test rather than a race to reproduce. `TunnelSupervisor` runs it:
//  it turns what happens into events, and carries out the effects.

import BBServiceKit

/// The waits between attempts while a connection method cannot connect: fast while an outage
/// might be a blip, then `steady` for as long as the method is selected.
///
/// One pace for every way a method can be down. A provider refusing before the tunnel ever
/// connected, a tunnel that dropped, a session restart that did not come back and a program
/// that will not stay up are retried alike, because to the person waiting they are the same
/// thing: clients cannot reach this server.
package struct ProxyRetryPace: Sendable, Equatable {
  package let fast: [Duration]
  package let steady: Duration
  /// How long a connection has to stay up before its next drop is a new incident, with fast
  /// retries again. A tunnel that is refused just after it connects (cloudflared rate-limited,
  /// a port taken) comes up long enough to announce itself and drops; without this each of
  /// those would start fresh, and it would be retried at the fast pace for ever.
  package let settledAfter: Duration
  /// The least time between two attempts that a returning network can bring forward. The
  /// path observer bounds one burst of transitions, not a link that keeps flapping.
  package let networkReturnFloor: Duration

  package init(
    fast: [Duration], steady: Duration, settledAfter: Duration = .seconds(300),
    networkReturnFloor: Duration = .seconds(5)
  ) {
    self.fast = fast
    self.steady = steady
    self.settledAfter = settledAfter
    self.networkReturnFloor = networkReturnFloor
  }

  /// Five minutes once the fast waits are spent, and for as long as the method is selected:
  /// the server comes back when its provider does, however long that takes.
  package static let standard = ProxyRetryPace(
    fast: [.seconds(5), .seconds(10), .seconds(20), .seconds(40), .seconds(80), .seconds(120)],
    steady: .seconds(300))

  /// The wait after `failures` consecutive failed attempts, counted from 1.
  package func delay(afterFailures failures: Int) -> Duration {
    failures >= 1 && failures <= fast.count ? fast[failures - 1] : steady
  }

  /// Whether the fast waits are spent: the point at which the person is told.
  package func isSteady(afterFailures failures: Int) -> Bool { failures > fast.count }
}

/// One connection method's state, and the decision for each thing that can happen to it.
package struct TunnelMachine: Sendable, Equatable {

  /// Why a method is not connected while it waits to try again.
  package struct Failure: Sendable, Equatable {
    /// One line for the connection row.
    package let reason: ServiceHealth.Reason
    /// A sentence for the "has stopped" notice, should the outage outlast the fast retries.
    package let detail: String

    package init(reason: ServiceHealth.Reason, detail: String) {
      self.reason = reason
      self.detail = detail
    }
  }

  package enum State: Sendable, Equatable {
    /// Not started, or stopped.
    case stopped
    /// An attempt is in flight. `after` is why the previous one failed, so the connection row
    /// keeps saying it while the next is tried.
    case connecting(after: Failure?)
    /// An address is published.
    case connected
    /// The provider is up and still working, and will publish when it has an address: a
    /// sign-in, a feature the account owner has to enable. Never retried: restarting would
    /// replace the link the person was sent.
    case pending(reason: ServiceHealth.Reason)
    /// A start refused for something only a person can fix. Never retried on a timer: an edit
    /// restarts the service, and `awaitingTool` says a program arriving answers it too.
    case waitingOnPerson(reason: ServiceHealth.Reason, awaitingTool: Bool)
    /// The tunnel dropped, or would not connect, and is tried again on the pace.
    case reconnecting(Failure)
    /// The provider's own end refused before there was a tunnel, and is tried again on the
    /// pace.
    case providerDown(Failure)
  }

  /// What an attempt came to.
  package enum Outcome: Sendable, Equatable {
    case connected
    case pending(reason: ServiceHealth.Reason)
    case needsPerson(reason: ServiceHealth.Reason, awaitingTool: Bool)
    case providerUnavailable(reason: ServiceHealth.Reason, detail: String)
    /// The provider was built and its tunnel would not come up.
    case connectFailed(detail: String)
  }

  package enum Event: Sendable, Equatable {
    case start
    case stop
    case attempted(Outcome)
    /// The tunnel went down on its own. `connectedFor` is how long it had been up, nil when
    /// it never published an address.
    case dropped(reason: String, connectedFor: Duration?)
    /// The provider published an address of its own accord.
    case addressPublished
    /// The provider is waiting on a person.
    case attentionRequired(summary: String)
    /// The wait before the next attempt is over.
    case retryDue
    /// A session that expires is due its scheduled restart, and the server is idle.
    case refreshDue
    /// The network came back. `sinceLastAttempt` is nil when nothing has been attempted.
    case networkReturned(sinceLastAttempt: Duration?)
    /// The program a refusal was waiting for is now available.
    case toolArrived
    /// The program the method runs was replaced: an update, a revert, another copy.
    case programReplaced
  }

  package enum Effect: Sendable, Equatable {
    /// Tear down whatever provider is running, then build one and connect it.
    case attempt
    /// The next attempt, after this long, replacing any wait already scheduled.
    case wait(Duration)
    /// The next attempt no later than this long from now.
    case waitAtMost(Duration)
    /// Raise the one "has stopped" notice: the fast retries are spent.
    case announceStillDown(detail: String)
    /// Schedule the session restart, for a provider that declares one.
    case armRefresh
    /// Disconnect the provider and end every wait.
    case tearDown
  }

  package private(set) var state: State = .stopped
  /// Failed attempts in the current incident, which sets the next wait.
  package private(set) var failures = 0
  /// Whether the "has stopped" notice is up. Publishing an address and stopping both withdraw
  /// it, so it is raised once per outage rather than once per attempt.
  package private(set) var announced = false
  /// Events that arrived while an attempt was in flight and that its outcome must not lose.
  private var toolArrivedMidAttempt = false
  private var replacedMidAttempt = false

  package let pace: ProxyRetryPace

  package init(pace: ProxyRetryPace) {
    self.pace = pace
  }

  /// Whether the method is waiting out the pace for its next attempt.
  package var isWaitingToRetry: Bool {
    switch state {
    case .reconnecting, .providerDown: true
    default: false
    }
  }

  package mutating func handle(_ event: Event) -> [Effect] {
    switch event {
    case .start:
      // From any state: a start is a fresh method, whatever was running.
      clearIncident()
      announced = false
      state = .connecting(after: nil)
      return [.attempt]

    case .stop:
      clearIncident()
      announced = false
      state = .stopped
      return [.tearDown]

    case .attempted(let outcome):
      guard case .connecting = state else { return [] }
      return finished(outcome)

    case .dropped(let reason, let connectedFor):
      switch state {
      case .connected, .pending: break
      // An attempt in flight reports its own outcome, and a method already waiting to retry
      // has no tunnel left to drop.
      default: return []
      }
      if let connectedFor, connectedFor >= pace.settledAfter { failures = 0 }
      return fail(
        into: State.reconnecting,
        Failure(reason: .notConnected, detail: reason))

    case .addressPublished:
      switch state {
      case .connected, .pending:
        state = .connected
        announced = false
      default: break
      }
      return []

    case .attentionRequired(let summary):
      switch state {
      case .connected, .pending: state = .pending(reason: .custom(summary))
      default: break
      }
      return []

    case .retryDue:
      guard isWaitingToRetry else { return [] }
      attemptFromWaiting()
      return [.attempt]

    case .refreshDue:
      guard case .connected = state else { return [] }
      // The session has been up for hours, so a restart that fails is a new incident.
      failures = 0
      state = .connecting(after: nil)
      return [.attempt]

    case .networkReturned(let since):
      guard isWaitingToRetry else { return [] }
      if let since, since < pace.networkReturnFloor {
        return [.waitAtMost(pace.networkReturnFloor - since)]
      }
      attemptFromWaiting()
      return [.attempt]

    case .toolArrived:
      switch state {
      case .waitingOnPerson(_, awaitingTool: true):
        state = .connecting(after: nil)
        return [.attempt]
      case .connecting:
        toolArrivedMidAttempt = true
        return []
      default:
        return []
      }

    case .programReplaced:
      switch state {
      case .connected, .pending, .reconnecting, .providerDown:
        // A new program is a fresh start, at the fast pace.
        failures = 0
        state = .connecting(after: nil)
        return [.attempt]
      case .connecting:
        replacedMidAttempt = true
        return []
      // A refusal for a token or a file is not answered by a new program, and a refusal for
      // the program itself is answered by `toolArrived`.
      case .waitingOnPerson, .stopped:
        return []
      }
    }
  }

  /// The attempt in flight has come to `outcome`.
  private mutating func finished(_ outcome: Outcome) -> [Effect] {
    let replaced = replacedMidAttempt
    let arrived = toolArrivedMidAttempt
    replacedMidAttempt = false
    toolArrivedMidAttempt = false

    switch outcome {
    case .connected, .pending:
      if replaced { return restart() }
      if case .pending(let reason) = outcome {
        state = .pending(reason: reason)
        return []
      }
      state = .connected
      announced = false
      return [.armRefresh]

    case .needsPerson(let reason, let awaitingTool):
      // A program that arrived, or replaced the missing one, while the attempt was looking
      // for it answers the refusal before it is made; waiting for the next tool event would
      // wait for one that has already happened.
      if awaitingTool, arrived || replaced { return restart() }
      failures = 0
      state = .waitingOnPerson(reason: reason, awaitingTool: awaitingTool)
      return []

    case .providerUnavailable(let reason, let detail):
      if replaced { return restart() }
      return fail(into: State.providerDown, Failure(reason: reason, detail: detail))

    case .connectFailed(let detail):
      if replaced { return restart() }
      return fail(
        into: State.reconnecting, Failure(reason: "could not connect", detail: detail))
    }
  }

  /// One more failure in this incident: wait on the pace, and tell the person once, when the
  /// fast waits are spent.
  private mutating func fail(
    into waiting: (Failure) -> State, _ failure: Failure
  ) -> [Effect] {
    failures += 1
    state = waiting(failure)
    var effects: [Effect] = []
    if pace.isSteady(afterFailures: failures), !announced {
      announced = true
      effects.append(.announceStillDown(detail: failure.detail))
    }
    effects.append(.wait(pace.delay(afterFailures: failures)))
    return effects
  }

  private mutating func restart() -> [Effect] {
    failures = 0
    state = .connecting(after: nil)
    return [.attempt]
  }

  /// Moves a waiting method to an attempt, keeping why it was waiting for the connection row.
  private mutating func attemptFromWaiting() {
    switch state {
    case .reconnecting(let failure), .providerDown(let failure):
      state = .connecting(after: failure)
    default: break
    }
  }

  private mutating func clearIncident() {
    failures = 0
    toolArrivedMidAttempt = false
    replacedMidAttempt = false
  }
}
