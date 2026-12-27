//  FirebaseSetupModelTests
//  The guided Firebase setup's state machine, without Google.
//
//  584 lines and, until now, no test: the largest untested thing in the package, and the one
//  whose failure mode costs the most: guided provisioning runs for minutes against somebody
//  else's service, and every recovery path in it exists because a real run went wrong there.
//
//  It looked untestable because most of it is network work. It is not, and nothing here
//  widens a `private` to pretend otherwise:
//
//    - The branches that matter are GUARDS, and they fire before anything is reached. No
//      sign-in, no token, no server: each has a defined answer, and each is one call away.
//    - `PushInterface.inspect(_:)` reads files and parses them. It touches no network, so a
//      drop of the wrong files is a real end-to-end path through the model.
//    - The model's whole reason for existing (that it survives the view going away) is a
//      question about state, and `refresh` is what threatens it.
//
//  The `PushInterface` below is a real one over an in-memory database with nothing in it,
//  which is exactly the state a server is in before setup. A fake would be asserting the fake.
//
//  See `Sources/BlueBubblesApp/Models/FirebaseSetupModel.swift`.

import BBInterfaces
import BBPersistence
import BBPushKit
import BBSettings
import BBTestCore
import BBTestSupport
import Foundation
import Testing

@testable import BlueBubblesApp

@Suite("Firebase setup model")
@MainActor
struct FirebaseSetupModelTests {

  /// A push capability over an empty store: no credentials, no running service.
  private struct EmptyPushSetup: PushSetupProviding {
    let settings: SettingsStore

    func pushInterface() async -> PushInterface {
      PushInterface(
        credentials: PushCredentialStore(secrets: InMemorySecretStore()),
        settings: settings,
        service: nil,
        deviceTokens: { [] },
        reloadPush: {},
        http: FakeHTTPTransport.unreachable()
      )
    }
  }

  private static func emptyPush() async throws -> EmptyPushSetup {
    EmptyPushSetup(
      settings: try await TestSettings.store()
    )
  }

  /// A file on disk with the given contents, cleaned up by the temporary directory.
  private static func file(named name: String, containing text: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-firebase-\(UUID().uuidString)-\(name)")
    try Data(text.utf8).write(to: url)
    return url
  }
  // MARK: - A real drop, with no network

  @Test("A file that is not a credential is rejected by name, with its own reason")
  func rejectsNonCredentialFiles() async throws {
    // Per-file reasons are the point: a drop of three files where one is wrong has to say
    // WHICH one, or the user re-drags all three.
    let model = FirebaseSetupModel()
    let push = try await Self.emptyPush()
    model.attach(push: push)
    let notACredential = try Self.file(named: "notes.json", containing: #"{"hello":"world"}"#)

    model.importFiles([notACredential])
    // Awaited, not polled. Sampling `rejectedFiles` and then asserting on `activity` was a
    // race the assertion lost whenever the scheduler took the gap between the two (they
    // are published one suspension point apart) and polling for `.idle` instead is worse,
    // because that is also the state the model starts in.
    await model.settle()

    #expect(model.rejectedFiles.count == 1)
    #expect(model.rejectedFiles.first?.name.hasSuffix("notes.json") == true)
    #expect(model.rejectedFiles.first?.reason.isEmpty == false)
    #expect(model.activity == .idle)
  }

  @Test("A file that cannot be read is reported as unreadable rather than as bad JSON")
  func rejectsUnreadableFiles() async throws {
    let model = FirebaseSetupModel()
    let push = try await Self.emptyPush()
    model.attach(push: push)
    let missing = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-does-not-exist-\(UUID().uuidString).json")

    model.importFiles([missing])
    await model.settle()

    #expect(model.rejectedFiles.first?.reason.contains("could not be read") == true)
  }

  // MARK: - The reason this type exists

  @Test("Refreshing the status leaves what an earlier operation put on screen alone")
  func refreshDoesNotClearExistingState() async throws {
    // The bug this type was extracted to fix. `refresh` runs from the view's `.task`, which
    // fires every time the screen appears, so a user who navigates away and back must not
    // find the page reset. Asserted here against a completed drop rather than a running job,
    // because that state is reachable without Google; the code path is the same one, and it
    // is the clearing that would be the bug.
    let model = FirebaseSetupModel()
    let push = try await Self.emptyPush()
    model.attach(push: push)
    let notACredential = try Self.file(named: "notes.json", containing: #"{"hello":"world"}"#)

    model.importFiles([notACredential])
    await model.settle()
    let rejectedBefore = model.rejectedFiles
    let outcomeBefore = model.outcome
    #expect(!rejectedBefore.isEmpty)

    await model.refresh()

    #expect(model.rejectedFiles.count == rejectedBefore.count)
    #expect(model.outcome?.id == outcomeBefore?.id)
    // It did do its own job.
    #expect(model.status != nil)
  }

  @Test("Detaching from the server clears what it said, and a refresh after it reads nothing")
  func detachClearsTheStatus() async throws {
    // The model outlives the server it is attached to. What the page showed about a server
    // that has stopped is not true of the next one, so a stop clears it, and nothing the
    // model is asked afterwards reaches the stopped server.
    let model = FirebaseSetupModel()
    let push = try await Self.emptyPush()
    model.attach(push: push)

    await model.refresh()
    #expect(model.status != nil)

    await model.detach()
    #expect(model.status == nil)
    #expect(model.activity == .idle)

    await model.refresh()
    #expect(model.status == nil)
  }

  // MARK: - Canceling

  @Test("Canceling says so, because nothing else on screen changes")
  func cancelReports() {
    let model = FirebaseSetupModel()

    model.cancelGuidedSetup()

    #expect(model.activity == .idle)
    #expect(!model.isChoosingProject)
    #expect(model.projectChoices.isEmpty)
    #expect(model.pendingKeyDecision == nil)
    #expect(model.pendingBillingProject == nil)
    #expect(model.outcome?.value == .done("Setup canceled. Nothing was created or changed."))
    #expect(model.outcome?.value.text.contains("Nothing was created") == true)
  }

  @Test("Canceling drops the sign-in with everything else")
  func cancelDropsTheToken() {
    // The token is private, so it is asserted through the behavior that depends on it:
    // after a cancel there is nothing to resume with, and `resumeAfterBilling` says so.
    let model = FirebaseSetupModel()
    model.cancelGuidedSetup()

    model.resumeAfterBilling()

    #expect(model.outcome?.value.isFailure == true)
    #expect(model.outcome?.value.text.contains("expired") == true)
  }

  @Test("A held sign-in never prints its token")
  func signInDoesNotPrint() {
    // Held for minutes between the steps of a run, so it is exactly the value somebody
    // interpolates into a log line or a transcript entry while debugging one.
    let signIn = GoogleSignIn("ya29.not-a-real-token")
    #expect(!"\(signIn)".contains("ya29"))
    #expect(!String(reflecting: signIn).contains("ya29"))
    var dumped = ""
    dump(signIn, to: &dumped)
    #expect(!dumped.contains("ya29"))
  }

  // MARK: - The billing recovery

  @Test("Resuming with no live sign-in explains, rather than failing confusingly later")
  func resumeWithoutTokenExplains() {
    // The token expires; the project does not. Saying so is the difference between a user
    // who knows to start again and pick the same project (reusing everything already
    // created) and one who assumes the project is broken and makes a second.
    let model = FirebaseSetupModel()

    model.resumeAfterBilling()

    #expect(model.outcome?.value.isFailure == true)
    #expect(model.outcome?.value.text.contains("Start setup again") == true)
    #expect(model.pendingBillingProject == nil)
  }

  @Test("There is no billing link until a project is actually waiting on one")
  func noBillingLinkWhenNothingIsWaiting() {
    let model = FirebaseSetupModel()
    #expect(model.billingConsoleURL == nil)
  }

  @Test("Dismissing the billing prompt leaves nothing to resume into")
  func dismissBillingClearsTheResume() {
    let model = FirebaseSetupModel()

    model.dismissBillingPrompt()

    #expect(model.pendingBillingProject == nil)
    model.resumeAfterBilling()
    #expect(model.outcome?.value.isFailure == true)
  }

  // MARK: - Guards

  @Test("Choosing a project with no live sign-in closes the picker and starts nothing")
  func chooseProjectWithoutTokenIsInert() {
    let model = FirebaseSetupModel()

    model.chooseProject("bluebubbles-1234")

    #expect(!model.isChoosingProject)
    #expect(model.activity == .idle)
    #expect(!model.isBusy)
  }

  @Test("An operation with no server does nothing at all")
  func noPushMeansNoRun() async throws {
    // The app opens before the server starts, so a model with no server attached is the
    // first state every page sees. Starting a run against none has to be a no-op rather than
    // a spinner that never stops.
    let model = FirebaseSetupModel()
    let anyFile = try Self.file(named: "notes.json", containing: "{}")

    model.sendTest()
    model.repairRules()
    model.disconnect()
    model.importFiles([anyFile])

    #expect(model.activity == .idle)
    #expect(!model.isBusy)
    #expect(model.transcript.isEmpty)
    #expect(model.rejectedFiles.isEmpty)
  }

  @Test("An empty drop is ignored before anything is started")
  func emptyDropIsIgnored() async throws {
    let model = FirebaseSetupModel()
    let push = try await Self.emptyPush()
    model.attach(push: push)

    model.importFiles([])

    #expect(model.activity == .idle)
    #expect(model.outcome == nil)
  }

  @Test("A second start while a run is in flight starts nothing and changes nothing")
  func overlappingStartsRunOnce() async throws {
    // Counted, because nothing else can tell: the rejected list is ASSIGNED and `activity`
    // ends `.idle`, so two overlapping drops leave the same page as one. Both calls land
    // before either body has had the main actor, which is exactly a double-clicked button.
    let model = FirebaseSetupModel()
    let push = try await Self.emptyPush()
    model.attach(push: push)
    let notACredential = try Self.file(named: "notes.json", containing: #"{"hello":"world"}"#)

    model.importFiles([notACredential])
    // A banner on screen while the first run is in flight, standing in for the step it
    // reports. The refused press must leave it there: it is the first run's, not the press's.
    model.cancelGuidedSetup()
    let banner = try #require(model.outcome)
    model.importFiles([notACredential])
    #expect(model.outcome?.id == banner.id)
    await model.settle()

    #expect(model.runsStarted == 1)
    #expect(model.rejectedFiles.count == 1)

    // And the guard holds only while the run does: the next press is a run of its own.
    model.importFiles([notACredential])
    await model.settle()
    #expect(model.runsStarted == 2)
  }

  // MARK: - Outcome identity

  @Test("Repeating an action produces a new outcome, so the second press is visible")
  func repeatedOutcomesAreDistinct() {
    // Documented on `StampedOutcome` and easy to regress by making it a bare outcome: an action
    // whose honest answer is the same twice would rewrite identical text, and the second
    // press would look like the button did nothing.
    let model = FirebaseSetupModel()

    model.cancelGuidedSetup()
    let first = model.outcome
    model.cancelGuidedSetup()
    let second = model.outcome

    #expect(first?.value == second?.value)
    #expect(first?.id != second?.id)
  }

  @Test("Every busy state can say what it is doing, and idle says nothing")
  func busyStatesAreLabeled() {
    // A busy state with no label is a spinner with no explanation, which is what this enum
    // replaced a set of Bools to avoid. Listed rather than derived: `Activity` is not
    // `CaseIterable`, and adding the conformance for a test would put a requirement on the
    // production type that nothing else wants.
    let busy: [FirebaseSetupModel.Activity] = [
      .signingIn, .provisioning, .importing, .sendingTest, .checkingRules, .disconnecting,
    ]
    for activity in busy {
      #expect(activity.isBusy, "\(activity)")
      #expect(activity.label != nil, "\(activity)")
    }
    #expect(!FirebaseSetupModel.Activity.idle.isBusy)
    #expect(FirebaseSetupModel.Activity.idle.label == nil)
  }
}
