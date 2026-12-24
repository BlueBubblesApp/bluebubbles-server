//  ServiceHealthAgreementTests
//  Every screen that sorts a service's state agrees with `ServiceHealth.classification`.
//
//  Home, the status line, the connection indicator, the published address and the background
//  list each read a service's state. Switching over the cases separately, they disagree: the
//  registry's state between a restart's stop and its start reads as "off" on one, "on its way"
//  on another, and a listener that failed to start on a third. Each reader still chooses its
//  own words; this holds which group each puts a state in.

import BBServiceKit
import BlueBubblesAppCore
import Testing

@testable import BlueBubblesApp

@Suite("Service health agreement")
struct ServiceHealthAgreementTests {

  static let states: [ServiceHealth] = [
    .running, .starting, .stopped,
    .degraded(reason: "building", progress: 0.4), .degraded(reason: "rate limited"),
    .failed(reason: "port in use"),
    .waiting(reason: .notStarted, on: .queued),
    .waiting(reason: "grant Full Disk Access", on: .permission),
    .waiting(reason: "sign in", on: .person),
    .inactive(reason: .notStarted), .inactive(reason: .notConnected),
    .inactive(reason: .disabledByConfiguration), .inactive(reason: .switchedOff),
    .inactive(reason: .dependencySwitchedOff), .inactive(reason: "no webhooks configured"),
  ]

  @Test("Home lists exactly the impaired and the down as problems, and counts the off as off")
  func home() {
    for health in Self.states {
      let rollup = HomeDashboard.rollup([ServiceIdentifier(rawValue: "svc"): health]) { _ in
        "Service"
      }
      let classification = health.classification
      #expect(
        !rollup.problems.isEmpty == [.impaired, .down].contains(classification),
        "\(health)")
      #expect((rollup.off == 1) == (classification == .off), "\(health)")
      #expect((rollup.running == 1) == (classification == .working), "\(health)")
    }
  }

  @Test("The status line asks for attention exactly when the state is worth noticing")
  func statusLine() {
    for health in Self.states {
      let line = ServiceStatusSummary.line(for: health)
      switch health.classification {
      case .working: #expect(line == nil, "\(health)")
      case .needsPerson, .impaired, .down: #expect(line?.tone == .attention, "\(health)")
      case .underway, .off: #expect(line?.tone == .informational, "\(health)")
      }
    }
  }

  @Test("The address is withheld exactly when the listener is down, off or waiting on a person")
  func reachability() {
    for health in Self.states {
      let reachable = APIReachability.of(
        isServerRunning: true, isListenerEnabled: true, listenerHealth: health
      ).showsAddress
      #expect(
        reachable == [.working, .underway, .impaired].contains(health.classification),
        "\(health)")
    }
  }

  @Test("The connection indicator says failed exactly when the selected method is down")
  func connection() {
    for health in Self.states {
      let activity = ConnectionActivity.resolve(
        method: "Tailscale", health: health, isSwitchedOff: false, strandedBy: nil)
      let failed = if case .failed = activity { true } else { false }
      #expect(failed == (health.classification == .down), "\(health)")
      let connected = if case .connected = activity { true } else { false }
      #expect(connected == (health.classification == .working), "\(health)")
    }
  }

  @Test("Only a state on its way is listed as background work")
  func backgroundActivity() {
    for health in Self.states
    where BackgroundActivity.forService(
      id: ServiceIdentifier(rawValue: "svc"), name: "Service", health: health) != nil
    {
      #expect(health.classification == .underway, "\(health)")
    }
  }

  @Test("Try Again is offered for a service that is down, never for one that is fine or on its way")
  func retry() {
    for health in Self.states {
      let offered = ServiceStatusSummary.offersRetry(for: health, isAwaitingPermission: false)
      switch health.classification {
      case .down: #expect(offered, "\(health)")
      case .working, .underway, .impaired, .off: #expect(!offered, "\(health)")
      case .needsPerson: break
      }
    }
  }
}
