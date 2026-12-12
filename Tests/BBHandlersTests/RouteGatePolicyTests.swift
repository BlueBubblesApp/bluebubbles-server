//  RouteGatePolicyTests
//  A route behind a switch says so in the route table, and no handler checks one itself.
//
//  Fourteen FaceTime handlers each opened with the same setting check, and the Send Later
//  gate existed in three versions and on none of cancel, edit or send-now. Both now come from
//  `requiring:` on the route, evaluated by `RouteGates` before the handler runs. These hold
//  the two halves of that: the declarations, route by route, and a scan of `BBHandlers` for
//  a handler that checks a switch for itself again.

import BBTestSupport
import Testing

@testable import BBHTTPAPI
@testable import BBHandlers

@Suite("Route gate declarations")
struct RouteGatePolicyTests {

  static let declaredGates = PolicyRule(
    rule: "A route behind a switch declares it in the route table; no handler checks a switch "
      + "itself.",
    fix: "Declare `requiring:` on the route in the route table and remove the `requireOn(` call.",
    home: "Sources/BBHandlers/CLAUDE.md, "
      + #""A route behind a switch declares it in the route table, never in its handler""#)

  /// Every group that can mount a FaceTime, Send Later or FindMy sharing route.
  private var groups: [RouteGroup] {
    RouteTable.groups + [
      AdditiveRoutes.faceTime, AdditiveRoutes.faceTimeIncoming, AdditiveRoutes.sendLater,
      AdditiveRoutes.findMySharing,
    ]
  }

  private func gates(of id: HandlerID) -> [[RouteGate]] {
    groups.flatMap { group in
      group.routes.filter { $0.handlerID == id }.map { group.resolve($0).gates }
    }
  }

  /// Every FaceTime route, `restart` included: the groups are mounted on every server, so
  /// the switch is the only thing standing between a default server and FaceTime.app.
  @Test("Every FaceTime route sits behind the FaceTime switch")
  func faceTimeRoutesAreGated() {
    let routes = groups.flatMap { group in
      group.routes
        .filter { $0.handlerID.rawValue.hasPrefix("facetime.") }
        .map { (route: $0, gates: group.resolve($0).gates) }
    }
    #expect(routes.count >= 12, "the FaceTime routes were not found")
    for (route, gates) in routes {
      #expect(gates.first == .faceTime, "\(route.handlerID.rawValue) is not behind .faceTime")
    }
  }

  @Test("Dialing and hand-off add their own switch after FaceTime's")
  func narrowerSwitches() {
    #expect(gates(of: .facetimeCall) == [[.faceTime, .faceTimeOutgoingCalls]])
    #expect(gates(of: .facetimeHandoff) == [[.faceTime, .faceTimeIncomingHandoff]])
  }

  @Test("Every Send Later route sits behind the Send Later gate, the read included")
  func sendLaterRoutesAreGated() {
    let ids: [HandlerID] = [
      .messageSendLater, .messagePendingScheduled, .messageSendScheduledNow,
      .messageReschedule, .messageCancelScheduled,
    ]
    for id in ids {
      #expect(gates(of: id) == [[.sendLater]], "\(id.rawValue)")
    }
    #expect(
      AdditiveRoutes.sendLater.routes.map(\.handlerID).sorted { $0.rawValue < $1.rawValue }
        == ids.sorted { $0.rawValue < $1.rawValue })
  }

  /// Development builds only: a release build mounts no sharing routes at all.
  @Test("Sharing this Mac's location sits behind its flag")
  func findMySharingIsGated() {
    #if DEBUG
      for route in AdditiveRoutes.findMySharing.routes {
        #expect(
          AdditiveRoutes.findMySharing.resolve(route).gates == [.findMyLocationSharing],
          "\(route.handlerID.rawValue)")
      }
    #endif
  }

  @Test("A group's gates come first, and a gate named twice is checked once")
  func gateOrder() throws {
    let group = RouteGroup(
      "Gated", requiring: [.faceTime],
      routes: [.init(.get, "x", .facetimeRecents, requiring: [.sendLater, .faceTime])])
    let route = try #require(group.routes.first)
    #expect(group.resolve(route).gates == [.faceTime, .sendLater])
  }

  @Test("No handler checks a switch itself")
  func noHandlerChecksASwitch() throws {
    // The one file that evaluates the gates the table declares.
    let allowed: Set<String> = ["Sources/BBHandlers/RouteGates.swift"]
    let files = try SourceScanner.swiftFiles(under: "Sources/BBHandlers", minimum: 20)
      .filter { !allowed.contains($0.path) }
    let offenses = SourceScanner.offenses(in: files) { _, line in
      line.code.contains("requireOn(")
    }
    #expect(offenses.isEmpty, Self.declaredGates.comment(offenses))
  }
}
