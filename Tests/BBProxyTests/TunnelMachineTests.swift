//  TunnelMachineTests
//  Every interleaving that has cost a connection method its address, as a line of events.
//
//  The machine is pure, so each of these is exact: no clock, no task, no provider. The
//  interleavings are the ones the five uncoordinated retry layers got wrong: a returning
//  network restarting a tunnel that was already reconnecting, a replaced program starting the
//  method beside a retry in flight, a program arriving while the attempt that found it missing
//  was still running, and a "has stopped" notice raised by two layers at once.

import BBProxy
import BBServiceKit
import Testing

@Suite("Tunnel state machine")
struct TunnelMachineTests {

  private static let pace = ProxyRetryPace.standard
  private static let fastCount = pace.fast.count

  private func started() -> TunnelMachine {
    var machine = TunnelMachine(pace: Self.pace)
    #expect(machine.handle(.start) == [.attempt])
    return machine
  }

  private func connected() -> TunnelMachine {
    var machine = started()
    #expect(machine.handle(.attempted(.connected)) == [.armRefresh])
    return machine
  }

  private let down = TunnelMachine.Outcome.providerUnavailable(
    reason: "the provider is down", detail: "The provider is down.")

  // MARK: - The pace

  @Test("A provider that keeps refusing is retried fast, then every five minutes, for ever")
  func paceThenSteady() {
    var machine = started()
    var waits: [TunnelMachine.Effect] = []
    for _ in 0..<(Self.fastCount + 3) {
      let effects = machine.handle(.attempted(down))
      waits.append(contentsOf: effects.filter { if case .wait = $0 { true } else { false } })
      #expect(machine.handle(.retryDue) == [.attempt])
    }
    let fast = Self.pace.fast.map { TunnelMachine.Effect.wait($0) }
    let expected = fast + Array(repeating: .wait(Self.pace.steady), count: 3)
    #expect(waits == expected)
  }

  @Test("The person is told once, when the fast retries are spent, and not again")
  func announcedOnce() {
    var machine = started()
    var announcements = 0
    for attempt in 1...(Self.fastCount + 5) {
      let effects = machine.handle(.attempted(down))
      let announced = effects.contains(.announceStillDown(detail: "The provider is down."))
      if announced {
        announcements += 1
        #expect(attempt == Self.fastCount + 1, "told at the wrong attempt")
      }
      _ = machine.handle(.retryDue)
    }
    #expect(announcements == 1)
  }

  @Test("A provider refusing is providerDown, with its own reason for the connection row")
  func providerDownCarriesItsReason() {
    var machine = started()
    _ = machine.handle(.attempted(down))
    #expect(
      machine.state
        == .providerDown(.init(reason: "the provider is down", detail: "The provider is down.")))
    // And an attempt in flight keeps saying it until it reports.
    _ = machine.handle(.retryDue)
    #expect(
      machine.state
        == .connecting(
          after: .init(reason: "the provider is down", detail: "The provider is down.")))
  }

  // MARK: - Waiting on a person

  @Test("Something only a person can fix is never retried on a timer")
  func needsPersonIsNotRetried() {
    var machine = started()
    #expect(machine.handle(.attempted(.needsPerson(reason: "no token", awaitingTool: false))) == [])
    #expect(machine.state == .waitingOnPerson(reason: "no token", awaitingTool: false))
    #expect(machine.handle(.retryDue) == [])
    #expect(machine.handle(.networkReturned(sinceLastAttempt: nil)) == [])
    #expect(machine.handle(.toolArrived) == [], "a token is not answered by a program")
    #expect(machine.handle(.programReplaced) == [])
  }

  @Test("A missing program starts the method the moment it arrives")
  func toolArrivalStarts() {
    var machine = started()
    _ = machine.handle(.attempted(.needsPerson(reason: "not installed", awaitingTool: true)))
    #expect(machine.handle(.toolArrived) == [.attempt])
  }

  /// The program arrived after the attempt looked for it and before the attempt reported the
  /// refusal: the tool event came first, and waiting for another would wait for ever.
  @Test("A program that arrives during the attempt that found it missing starts the method")
  func toolArrivalMidAttemptIsKept() {
    var machine = started()
    #expect(machine.handle(.toolArrived) == [])
    #expect(
      machine.handle(.attempted(.needsPerson(reason: "not installed", awaitingTool: true)))
        == [.attempt])
  }

  @Test("A replacement that supplies the missing program during the attempt starts it too")
  func replacementMidAttemptAnswersAToolWait() {
    var machine = started()
    #expect(machine.handle(.programReplaced) == [])
    #expect(
      machine.handle(.attempted(.needsPerson(reason: "not installed", awaitingTool: true)))
        == [.attempt])
  }

  @Test("A pending provider is waited for, not retried")
  func pendingIsHeld() {
    var machine = started()
    #expect(machine.handle(.attempted(.pending(reason: "signing in"))) == [])
    #expect(machine.state == .pending(reason: "signing in"))
    #expect(machine.handle(.networkReturned(sinceLastAttempt: nil)) == [])
    _ = machine.handle(.attentionRequired(summary: "waiting for you to sign in"))
    #expect(machine.state == .pending(reason: "waiting for you to sign in"))
    _ = machine.handle(.addressPublished)
    #expect(machine.state == .connected)
  }

  // MARK: - A returning network

  /// The bug that started this: the network came back while the tunnel was reconnecting, and
  /// the restart it brought tore that reconnect down.
  @Test("A returning network leaves a tunnel that is connected or reconnecting alone")
  func networkReturnLeavesWorkAlone() {
    var machine = connected()
    #expect(machine.handle(.networkReturned(sinceLastAttempt: .seconds(600))) == [])

    _ = machine.handle(.dropped(reason: "gone", connectedFor: .seconds(600)))
    _ = machine.handle(.retryDue)
    #expect(
      machine.state
        == .connecting(
          after: .init(reason: .notConnected, detail: "gone")))
    #expect(
      machine.handle(.networkReturned(sinceLastAttempt: .seconds(600))) == [],
      "an attempt in flight was restarted")
  }

  @Test("A returning network tries a method waiting out its pace at once")
  func networkReturnHastensAWait() {
    var machine = started()
    for _ in 0..<(Self.fastCount + 1) {
      _ = machine.handle(.attempted(down))
      _ = machine.handle(.retryDue)
    }
    _ = machine.handle(.attempted(down))
    #expect(machine.isWaitingToRetry)
    #expect(machine.handle(.networkReturned(sinceLastAttempt: .seconds(60))) == [.attempt])
    // The pace is not reset: a provider still down after the return goes on at the steady
    // pace rather than starting the fast retries over.
    #expect(machine.handle(.attempted(down)) == [.wait(Self.pace.steady)])
  }

  @Test("A flapping link cannot bring attempts closer together than the floor")
  func networkReturnFloor() {
    var machine = started()
    _ = machine.handle(.attempted(down))
    let since = Duration.seconds(2)
    #expect(
      machine.handle(.networkReturned(sinceLastAttempt: since))
        == [.waitAtMost(Self.pace.networkReturnFloor - since)])
  }

  // MARK: - Drops

  @Test("A drop is reconnected on the pace, and says not connected")
  func dropReconnects() {
    var machine = connected()
    #expect(
      machine.handle(.dropped(reason: "The tunnel exited.", connectedFor: .seconds(600)))
        == [.wait(Self.pace.fast[0])])
    #expect(
      machine.state
        == .reconnecting(
          .init(
            reason: .notConnected, detail: "The tunnel exited.")))
  }

  /// cloudflared rate-limited comes up long enough to announce itself and drops. Each of
  /// those starting a fresh incident would retry it at the fast pace for ever.
  @Test("A tunnel that drops straight after connecting stays in the same incident")
  func flappingAdvancesThePace() {
    var machine = connected()
    var waits: [TunnelMachine.Effect] = []
    for _ in 0..<(Self.fastCount + 2) {
      let effects = machine.handle(.dropped(reason: "gone", connectedFor: .seconds(2)))
      waits.append(contentsOf: effects.filter { if case .wait = $0 { true } else { false } })
      _ = machine.handle(.retryDue)
      _ = machine.handle(.attempted(.connected))
    }
    #expect(waits.last == .wait(Self.pace.steady))
  }

  @Test("A tunnel that stayed up before it dropped starts at the fast pace again")
  func settledDropIsANewIncident() {
    var machine = connected()
    for _ in 0..<(Self.fastCount + 2) {
      _ = machine.handle(.dropped(reason: "gone", connectedFor: .seconds(2)))
      _ = machine.handle(.retryDue)
      _ = machine.handle(.attempted(.connected))
    }
    #expect(
      machine.handle(.dropped(reason: "gone", connectedFor: Self.pace.settledAfter))
        == [.wait(Self.pace.fast[0])])
  }

  @Test("A drop reported while an attempt is in flight is the attempt's to report")
  func dropDuringAttemptIsIgnored() {
    var machine = started()
    #expect(machine.handle(.dropped(reason: "gone", connectedFor: nil)) == [])
    #expect(machine.state == .connecting(after: nil))
  }

  // MARK: - A replaced program

  @Test("A replaced program restarts a running method, once")
  func replacementRestarts() {
    var machine = connected()
    #expect(machine.handle(.programReplaced) == [.attempt])
    // A second report while that restart is in flight is folded into it.
    #expect(machine.handle(.programReplaced) == [])
    #expect(machine.handle(.attempted(.connected)) == [.attempt])
    #expect(machine.handle(.attempted(.connected)) == [.armRefresh])
  }

  @Test("A replaced program is tried at once by a method waiting out its pace")
  func replacementCutsAWaitShort() {
    var machine = started()
    _ = machine.handle(.attempted(down))
    #expect(machine.handle(.programReplaced) == [.attempt])
    #expect(machine.handle(.attempted(down)) == [.wait(Self.pace.fast[0])], "pace not reset")
  }

  // MARK: - The session restart

  @Test("A session restart that fails is retried on the pace, as a fresh incident")
  func refreshFailureUsesThePace() {
    var machine = connected()
    #expect(machine.handle(.refreshDue) == [.attempt])
    #expect(
      machine.handle(.attempted(.connectFailed(detail: "The session could not be opened.")))
        == [.wait(Self.pace.fast[0])])
  }

  @Test("A session restart is only for a connected method")
  func refreshOnlyWhenConnected() {
    var machine = started()
    #expect(machine.handle(.refreshDue) == [])
    _ = machine.handle(.attempted(down))
    #expect(machine.handle(.refreshDue) == [])
  }

  // MARK: - Stopping

  @Test("Stopping ends everything, and nothing that arrives afterwards starts an attempt")
  func stopIsFinal() {
    var machine = started()
    _ = machine.handle(.attempted(down))
    #expect(machine.handle(.stop) == [.tearDown])
    for event: TunnelMachine.Event in [
      .retryDue, .refreshDue, .toolArrived, .programReplaced, .addressPublished,
      .networkReturned(sinceLastAttempt: nil),
      .dropped(reason: "gone", connectedFor: nil),
      .attempted(.connected),
    ] {
      #expect(machine.handle(event) == [], "\(event) acted on a stopped method")
    }
    #expect(machine.state == .stopped)
  }

  @Test("A start from any state begins afresh, with the fast pace and no notice owed")
  func startIsFresh() {
    var machine = started()
    for _ in 0..<(Self.fastCount + 1) {
      _ = machine.handle(.attempted(down))
      _ = machine.handle(.retryDue)
    }
    #expect(machine.announced)
    #expect(machine.handle(.start) == [.attempt])
    #expect(!machine.announced)
    #expect(machine.handle(.attempted(down)) == [.wait(Self.pace.fast[0])])
  }
}
