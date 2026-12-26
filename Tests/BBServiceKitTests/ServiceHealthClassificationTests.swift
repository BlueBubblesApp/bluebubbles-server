//  ServiceHealthClassificationTests
//  Which group every state is in: working, on its way, off, waiting on a person, impaired, or
//  down. Each reader of a health decides through this, so the table here is what every screen
//  says about a state, and a change to it is a change to all of them at once.

import BBServiceKit
import Testing

@Suite("Service health classification")
struct ServiceHealthClassificationTests {

  @Test(
    "Every state is in the group its meaning puts it in",
    arguments: [
      (ServiceHealth.running, ServiceHealth.Classification.working),
      (.starting, .underway),
      (.degraded(reason: "building", progress: 0.4), .underway),
      (.degraded(reason: "rate limited"), .impaired),
      (.failed(reason: "port in use"), .down),
      (.stopped, .down),
      (.waiting(reason: .notStarted, on: .queued), .underway),
      (.waiting(reason: "grant Full Disk Access", on: .permission), .needsPerson),
      (.waiting(reason: "sign in", on: .person), .needsPerson),
      (.inactive(reason: .notStarted), .underway),
      (.inactive(reason: .notConnected), .underway),
      (.inactive(reason: .disabledByConfiguration), .off),
      (.inactive(reason: .switchedOff), .off),
      (.inactive(reason: .dependencySwitchedOff), .off),
      (.inactive(reason: "no webhooks configured"), .off),
    ])
  func classification(health: ServiceHealth, expected: ServiceHealth.Classification) {
    #expect(health.classification == expected)
  }

  /// A literal spelled like a named reason is `.custom`, and a service saying it in its own
  /// words is deliberately off: only the registry's own reasons mean "on its way".
  @Test("Only the registry's named reasons put an inactive service on its way")
  func customReasonIsNeverUnderway() {
    #expect(ServiceHealth.inactive(reason: .custom("not started")).classification == .off)
  }

  @Test("The reason is the one the state carries, and nil for a state without one")
  func reason() {
    #expect(ServiceHealth.failed(reason: "port in use").reason == "port in use")
    #expect(ServiceHealth.waiting(reason: .notStarted, on: .queued).reason == .notStarted)
    #expect(ServiceHealth.stopped.reason == nil)
    #expect(ServiceHealth.running.reason == nil)
  }
}
