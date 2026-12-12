//  ServerLifecycleTests
//  The list that undoes a start: what was attached, each beside its own detach.
//
//  These pin the properties `AppModel` relies on: every attach is undone, in reverse, exactly
//  once, and a child whose attach threw is not detached. `AppModelStartTests` drives the
//  real start against a stub server; `FrontEndPlumbingPolicyTests` holds the other half: that
//  `AppModel` attaches every child through the list and detaches none by hand.

import BBTestSupport
import Foundation
import Testing

@testable import BlueBubblesApp

@Suite("Server lifecycle")
@MainActor
struct ServerLifecycleTests {

  /// A child that records when it was detached.
  private final class Child: ServerAttachable {
    let name: String
    let log: Log
    init(_ name: String, log: Log) {
      self.name = name
      self.log = log
    }
    func detach() async { log.events.append(name) }
  }

  private final class Log {
    var events: [String] = []
  }

  private struct Refused: Error {}

  @Test("Detaching undoes every attach, the most recent first, and only once")
  func detachesInReverseOnce() async {
    let log = Log()
    let attachments = ServerAttachments()
    await attachments.attach(Child("storage", log: log)) { _ in }
    attachments.onDetach("server") { log.events.append("server") }
    await attachments.attach(Child("alerts", log: log)) { _ in }

    await attachments.detachAll()
    #expect(log.events == ["alerts", "server", "storage"])
    #expect(attachments.names.isEmpty)

    // A second teardown (a stop after a failed start, say) finds nothing to repeat.
    await attachments.detachAll()
    #expect(log.events == ["alerts", "server", "storage"])
  }

  @Test("A child whose attach threw is not detached; everything before it is")
  func failedAttachIsNotRecorded() async {
    let log = Log()
    let attachments = ServerAttachments()
    await attachments.attach(Child("storage", log: log)) { _ in }
    await #expect(throws: Refused.self) {
      try await attachments.attach(Child("broken", log: log)) { _ in throw Refused() }
    }

    await attachments.detachAll()
    #expect(log.events == ["storage"])
  }

  @Test("A model with no server has nothing attached and stopping it is harmless")
  func stoppingAnIdleModel() async {
    let model = AppModel()
    #expect(model.attachments.names.isEmpty)
    await model.stop()
    #expect(model.phase == .idle)
  }
}
