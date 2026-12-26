//  SubscriptionPageModelTests
//  The Subscription page's sequence, through faked doors.
//
//  What is asserted is the order Activate runs in (store the key, clear the field, exchange it
//  at once, read the status again), that a refused write keeps the key in the field to be
//  corrected and does not exchange, that what the license service said is the runner's
//  outcome and a plain yes says nothing, and that every action is run as the operator.

import BBCore
import BBInterfaces
import BBLicenseModel
import BBLicenseRuntime
import BlueBubblesAppCore
import Testing

@Suite("Subscription page model")
@MainActor
struct SubscriptionPageModelTests {

  private struct Refused: Error {}

  /// Records each door in the order it was called.
  @MainActor
  final class Script {
    var calls: [String] = []
    var storeFails = false
    var exchange: RefreshOutcome? = .refreshed(.pro)
    var actors: [AuditActor?] = []
  }

  private func page(_ script: Script) -> SubscriptionPageModel {
    SubscriptionPageModel(
      doors: .init(
        report: {
          script.calls.append("report")
          return SubscriptionReport(status: .none)
        },
        storeKey: { key in
          script.calls.append("store \(key)")
          script.actors.append(AuditContext.current?.actor)
          if script.storeFails { throw Refused() }
        },
        exchange: {
          script.calls.append("exchange")
          return script.exchange
        },
        remove: {
          script.calls.append("remove")
          script.actors.append(AuditContext.current?.actor)
        }))
  }

  @Test("Activate stores the key, clears the field, exchanges it, then reads again")
  func activateOrder() async {
    let script = Script()
    let model = page(script)
    model.keyField = "  ABCD-EFGH  "

    await model.activate()

    #expect(script.calls == ["store ABCD-EFGH", "exchange", "report"])
    #expect(model.keyField.isEmpty)
    #expect(model.runner.outcome == nil, "a plain yes says nothing")
    #expect(model.screen.state.value != nil)
    #expect(script.actors == [.operator])
  }

  @Test("A refused write keeps the key to be corrected, and nothing is exchanged")
  func refusedWrite() async {
    let script = Script()
    script.storeFails = true
    let model = page(script)
    model.keyField = "ABCD-EFGH"

    await model.activate()

    #expect(script.calls == ["store ABCD-EFGH", "report"])
    #expect(model.keyField == "ABCD-EFGH")
    #expect(model.runner.outcome?.isFailure == true)
  }

  @Test("An empty field activates nothing")
  func emptyField() async {
    let script = Script()
    let model = page(script)
    model.keyField = "   "
    #expect(!model.canActivate)

    await model.activate()

    #expect(script.calls.isEmpty)
  }

  @Test("What the license service refused is said, in the policy's words")
  func checkSaysTheRefusal() async {
    let script = Script()
    script.exchange = .revoked
    let model = page(script)

    await model.check()

    #expect(script.calls == ["exchange", "report"])
    #expect(model.runner.outcome == .failed("That license is no longer active."))
  }

  @Test("Remove runs as the operator, then reads again")
  func removeRereads() async {
    let script = Script()
    let model = page(script)

    await model.remove()

    #expect(script.calls == ["remove", "report"])
    #expect(script.actors == [.operator])
    #expect(model.runner.outcome == nil)
    #expect(!model.runner.isRunning)
  }
}
