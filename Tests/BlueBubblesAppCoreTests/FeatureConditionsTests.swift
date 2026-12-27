//  FeatureConditionsTests
//  The features cards are assessed against what the followed runtime says, and against the
//  page's presence only before the runtime has said anything.
//
//  `CapabilityAssessmentTests` holds every row of the card to `assess` for the same conditions;
//  this holds the app to building those conditions from the right facts: the runtime's
//  connected helpers, the Messages helper's report for this Mac's release only, and the
//  starting second `PrivateAPIPresence` treats as connected.

import BBPrivateAPI
import BBPrivateAPICatalog
import BBPrivateAPIContract
import BlueBubblesAppCore
import Testing

@Suite("Feature conditions")
struct FeatureConditionsTests {

  static let missingPolls = HelperCapabilityReport(resolved: [.polls: false])

  @Test("The runtime's helpers and the Messages helper's report are what a row is assessed on")
  func followsTheRuntime() {
    let state = PrivateAPIRuntime.State(
      outcome: .running, connectedProcesses: [.messages], capabilityReport: Self.missingPolls)
    let conditions = CapabilityConditions(
      macOSMajor: 27, presence: .connected, state: state, runningMacOSMajor: 27)
    #expect(conditions.connectedHelpers == [.messages])
    #expect(conditions.helperReport == Self.missingPolls)

    // And the card drawn from them says what the route would.
    let rows = PrivateAPICapability.listing(conditions, privateAPIConnected: true, tier: .pro)
    let polls = rows.first { $0.id == "feature:\(PrivateAPICapability.polls.id)" }
    #expect(polls?.availability == .missingFromMessages)
  }

  @Test("Before the runtime has a state, a starting service reads as every helper connected")
  func startingIsConnected() {
    let starting = CapabilityConditions(
      macOSMajor: 27, presence: .connected, state: nil, runningMacOSMajor: 27)
    #expect(starting.connectedHelpers == Set(HelperHost.allCases))
    #expect(starting.helperReport == nil)

    let off = CapabilityConditions(
      macOSMajor: 27, presence: .notEnabled, state: nil, runningMacOSMajor: 27)
    #expect(off.connectedHelpers.isEmpty)
  }

  @Test("The report describes this Mac, so another release is assessed from the table")
  func reportIsForThisReleaseOnly() {
    let state = PrivateAPIRuntime.State(
      outcome: .running, connectedProcesses: [.messages], capabilityReport: Self.missingPolls)
    let other = CapabilityConditions(
      macOSMajor: 26, presence: .connected, state: state, runningMacOSMajor: 27)
    #expect(other.helperReport == nil)
    #expect(other.connectedHelpers == [.messages])
  }
}
