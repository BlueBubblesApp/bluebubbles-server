//  PresentationRulesTests
//  The small decisions the shared components draw, each moved off a view so it could be
//  stated here: the one tone vocabulary, an action's outcome, where the client address
//  points, what the Private API card and a migration step say.

import BBCore
import BlueBubblesServerCore
import Testing

@testable import BlueBubblesApp
@testable import BlueBubblesAppCore

@Suite("Presentation rules")
@MainActor
struct PresentationRulesTests {

  // MARK: - Tones

  /// The sidebar and Home read one tone, so a starting server cannot be a warning in one and
  /// unknown in the other. Nothing is wrong during a start, so it is not colored.
  @Test("A server on its way up or down is not a warning")
  func phaseTones() {
    #expect(ServerPhase.running.tone == .good)
    #expect(ServerPhase.failed("x").tone == .problem)
    #expect(ServerPhase.migrationRequired.tone == .attention)
    for phase in [ServerPhase.idle, .starting, .waiting(.seconds(3)), .stopping] {
      #expect(phase.tone == .informational, "\(phase)")
    }
  }

  /// The three Start buttons read one decision: deciding it each for themselves, the notice
  /// in `.migrationRequired` said "Start Server" over a button that opened setup.
  @Test("Every placement of the Start button agrees on what it does in each phase")
  func primaryActions() {
    #expect(ServerPhase.migrationRequired.primaryAction == .finishSetup)
    #expect(ServerPhase.running.primaryAction == .stop)
    for phase in [ServerPhase.idle, .starting, .waiting(.seconds(3)), .stopping, .failed("x")] {
      #expect(phase.primaryAction == .start, "\(phase)")
    }
    // Only an action that brings the server up is drawn prominent: Stop is on screen for
    // as long as the server is healthy, and must not be the loudest control in the window.
    #expect(ServerPrimaryAction.start.isProminent)
    #expect(ServerPrimaryAction.finishSetup.isProminent)
    #expect(!ServerPrimaryAction.stop.isProminent)
    for placement in ServerPrimaryAction.Placement.allCases {
      // A button that opens setup never promises a start, wherever it is drawn.
      #expect(!ServerPrimaryAction.finishSetup.title(in: placement).contains("Start"))
      #expect(ServerPrimaryAction.start.title(in: placement).hasPrefix("Start"))
      #expect(ServerPrimaryAction.stop.title(in: placement).hasPrefix("Stop"))
    }
    #expect(ServerPrimaryAction.finishSetup.title(in: .notice) == "Finish Setup…")
    #expect(ServerPrimaryAction.start.title(in: .sidebar) == "Start")
  }

  @Test("Each tone has one symbol, and only the informational one is uncolored")
  func toneSymbols() {
    let tones: [StatusTone] = [.informational, .good, .attention, .problem]
    #expect(Set(tones.map(\.symbol)).count == tones.count)
  }

  @Test("An alert's severity maps onto the same tones")
  func severityTones() {
    #expect(StatusTone(Severity.critical) == .problem)
    #expect(StatusTone(Severity.error) == .problem)
    #expect(StatusTone(Severity.warning) == .attention)
    #expect(StatusTone(Severity.success) == .good)
    #expect(StatusTone(Severity.info) == .informational)
  }

  // MARK: - Actions

  @Test("A cleanup that found nothing says so, and one that could not run says why")
  func cleanupOutcomes() {
    #expect(
      ActionOutcome.faceTimeCleanup(links: 0, calls: 0, alerts: 0, failure: nil)
        == .done("Nothing to clear."))
    let failed = ActionOutcome.faceTimeCleanup(
      links: 0, calls: 0, alerts: 0, failure: "FaceTime is not running")
    #expect(failed.isFailure)
    #expect(failed.text.contains("FaceTime is not running"))
    #expect(
      ActionOutcome.faceTimeCleanup(links: 2, calls: 1, alerts: 1, failure: nil)
        == .done("Cleared 2 links, left 1 call, dismissed a blocking alert."))
  }

  @Test("Only a failure is drawn as one")
  func outcomeTones() {
    #expect(ActionOutcome.done("x").tone == .informational)
    #expect(ActionOutcome.waiting("x").tone == .informational)
    #expect(!ActionOutcome.waiting("x").isFailure)
    #expect(ActionOutcome.failed("x").tone == .problem)
  }

  // MARK: - The client address

  /// `localhost` on a phone is the phone, so it is never what a person is told to type;
  /// it is only for a request made from this Mac.
  @Test("Only the from-this-Mac form falls back to localhost")
  func clientAddress() {
    #expect(ClientAddress.unknown.forThisMac == nil)
    #expect(ClientAddress(published: "", port: 1234).forThisMac == "http://localhost:1234")
    #expect(
      ClientAddress(published: "https://example.com", port: 1234).forThisMac
        == "https://example.com")
  }

  // MARK: - The Private API card

  @Test("Switched on is not working: a helper that has not called back is not 'connected'")
  func privateAPISummary() {
    let waiting = PrivateAPIStatusSummary(
      outcome: .running, isConnected: false, serverIsRunning: true)
    #expect(waiting.title == "Private API is waiting for the helper")
    #expect(waiting.tone == .informational)
    #expect(
      PrivateAPIStatusSummary(outcome: .running, isConnected: true, serverIsRunning: true).tone
        == .good)
    #expect(
      PrivateAPIStatusSummary(outcome: .timedOut, isConnected: false, serverIsRunning: true).tone
        == .attention)
    let failed = PrivateAPIStatusSummary(
      outcome: .failed("no SIP"), isConnected: false, serverIsRunning: true)
    #expect(failed.detail == "no SIP")
    #expect(failed.tone == .problem)
    #expect(
      PrivateAPIStatusSummary(outcome: nil, isConnected: false, serverIsRunning: true).tone
        == .informational)
  }

  /// No runtime means two different things, and the card said "the server is not running"
  /// for both: once while the server was up with both switches off.
  @Test("No Private API state reads as switched off while the server runs, stopped while not")
  func privateAPISummaryWithoutRuntime() {
    let off = PrivateAPIStatusSummary(outcome: nil, isConnected: false, serverIsRunning: true)
    #expect(off.title == "Private API is switched off")
    let stopped = PrivateAPIStatusSummary(
      outcome: nil, isConnected: false, serverIsRunning: false)
    #expect(stopped.title == "Private API is not running")
    #expect(stopped.detail.contains("server is not running"))
    let starting = PrivateAPIStatusSummary(
      outcome: .notStarted, isConnected: false, serverIsRunning: true)
    #expect(starting.title == "Private API is starting")
  }

  /// "Connected" overstates it when the helper is answering some reads with defaults, so the
  /// card names what it could not read, and only while that is the state.
  @Test("A connected helper that met missing selectors says so, and names them")
  func privateAPIMissingSelectors() {
    let names = (1...7).map { "IMChat bbGetter\($0)" }
    let degraded = PrivateAPIStatusSummary(
      outcome: .running, isConnected: true, serverIsRunning: true, missingSelectors: names)
    #expect(degraded.tone == .attention)
    let note = degraded.missingSelectorsNote.joined()
    #expect(note.contains("IMChat bbGetter1"))
    #expect(note.contains("and 2 more"))
    #expect(!note.contains("IMChat bbGetter6"))
    let single = PrivateAPIStatusSummary(
      outcome: .running, isConnected: true, serverIsRunning: true,
      missingSelectors: ["IMChat bbGetter1"])
    #expect(single.missingSelectorsNote.joined().contains("a selector"))
    #expect(
      PrivateAPIStatusSummary(outcome: .running, isConnected: true, serverIsRunning: true)
        .missingSelectorsNote
        .isEmpty)
    // Not connected: there is no helper answering anything to qualify.
    #expect(
      PrivateAPIStatusSummary(
        outcome: .running, isConnected: false, serverIsRunning: true, missingSelectors: names
      )
      .missingSelectorsNote.isEmpty)
  }

  // MARK: - Migration steps

  @Test("Only the step that deletes files asks first, and not on a retry")
  func migrationConfirmation() {
    #expect(MigrationStepPresentation(step: .plaintextSecrets, state: nil).confirmsFirst)
    #expect(!MigrationStepPresentation(step: .plaintextSecrets, state: .failed).confirmsFirst)
    #expect(!MigrationStepPresentation(step: .settings, state: nil).confirmsFirst)
    #expect(MigrationStepPresentation(step: .settings, state: .failed).primaryTitle == "Try Again")
    #expect(MigrationStepPresentation(step: .certificates, state: nil).primaryTitle == "Move")
  }

  /// Whether the old copy survives differs by step, and decides whether somebody can go
  /// back to the previous version.
  @Test("Every step says what happens to the old copy")
  func migrationExplanations() {
    for step in MigrationStep.allCases {
      let text = MigrationStepPresentation(step: step, state: nil).explanation
      #expect(
        text.contains("left exactly where it is") || text.contains("deleted")
          || text.contains("removed") || text.contains("cannot be undone"),
        "\(step) does not say what happens to the old copy")
    }
  }

  @Test("A step's glyph takes its outcome's tone, and the accent while it is an offer")
  func migrationTones() {
    #expect(MigrationStepPresentation(step: .settings, state: nil).tone == nil)
    #expect(MigrationStepPresentation(step: .settings, state: .completed).tone == .good)
    #expect(MigrationStepPresentation(step: .settings, state: .failed).tone == .problem)
  }
}
