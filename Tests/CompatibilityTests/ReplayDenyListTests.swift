//  ReplayDenyListTests
//  The fixture replay is not allowed to act on the machine it runs on.
//
//  Not a tidiness rule. The first run of the harness LOCKED the Mac it ran on and
//  restarted Messages, on a machine being used over a remote session: the corpus contains
//  recordings of `mac/lock` and `mac/imessage/restart`, and replaying a recording means
//  making the call again for real. The guard is `disruptsHost`, declared on each such route in
//  the route table and read by `FixtureReplay` through `RouteReach`; this file is the
//  assertion that the guard still covers the routes it was written for, checked against the
//  corpus as it actually is rather than against the declaration's own contents.
//
//  Both directions matter. Nothing that sends may replay, and note that "the helper is not
//  connected" is NOT what makes that safe, since the AppleScript backend needs no helper and
//  will happily message a real person. But the read-only POSTs (`message/query`,
//  `chat/query`) must still replay, because a deny-list broad enough to be safe and broad
//  enough to be useless is easy to write by accident and looks identical in CI.
//
//  → `docs/TESTING.md` § "The parity harness".

import BBHTTPAPI
import BBParity
import Foundation
import Testing

@Suite("Replay deny-list")
struct ReplayDenyListTests {

  /// The harness locked the Mac it ran on during its first run. Asserted, not assumed.
  @Test("No fixture that acts on the machine is ever replayed")
  func destructiveFixturesAreRefused() throws {
    let fixtures = try RecordedFixture.loadAll(from: FixtureCorpusTests.corpusRoot)
    let routes = ReplayTierSelection.routeReach
    let replayable = fixtures.filter { !FixtureReplay.isDestructive($0, routes: routes) }
      .map { "\($0.request.method) \($0.request.routePath)" }

    for route in ["POST /api/v1/mac/lock", "POST /api/v1/mac/imessage/restart"] {
      #expect(!replayable.contains(route), "\(route) would be replayed for real")
    }
    // Nothing that sends, either: the AppleScript backend needs no helper, so "the
    // helper is not connected" is not what makes this safe.
    #expect(!replayable.contains { $0.hasPrefix("POST /api/v1/message/text") })
    #expect(!replayable.contains { $0.hasPrefix("POST /api/v1/message/attachment") })
    #expect(!replayable.contains { $0.hasPrefix("POST /api/v1/message/multipart") })
    #expect(!replayable.contains { $0.hasPrefix("POST /api/v1/message/react") })
    // Nor the v2 writes that reach the real iCloud account. A list of "sending" prefixes
    // that did not name `/api/v2/icloud/` classified both as server-local, and so as safe.
    #expect(!replayable.contains("POST /api/v2/icloud/findmy/friend/request"))
    #expect(!replayable.contains("POST /api/v2/icloud/findmy/sharing/start"))

    // And the read-only POSTs survive it, because a deny-list broad enough to be safe and
    // broad enough to be useless is easy to write by accident.
    #expect(replayable.contains("POST /api/v1/message/query"))
    #expect(replayable.contains("POST /api/v1/chat/query"))
  }

  /// The routes the table declares as acting on the machine, pinned as a literal.
  ///
  /// The declaration is one argument on a route, and deleting it compiles, passes every
  /// other suite, and puts `POST /mac/lock` back in reach of the replay. Spelled out here
  /// so removing one is a visible, reviewed change to this list, and adding one is too.
  @Test("Exactly these routes are declared as disrupting the host")
  func hostDisruptingRoutesArePinned() {
    let pinned: Set<String> = [
      // Locks the screen. Nothing recovers from this without the operator's password.
      "POST /api/v1/mac/lock",
      // Quits and relaunches Messages.app.
      "POST /api/v1/mac/imessage/restart",
      // The same for FaceTime.app.
      "POST /api/v2/facetime/restart",
      // Tear down every service, or the whole process.
      "GET /api/v1/server/restart/soft",
      "GET /api/v1/server/restart/hard",
      // Downloads and installs a new build of the server.
      "POST /api/v1/server/update/install",
    ]
    #expect(RouteTable.hostDisruptingRoutes == pinned)
    #expect(ReplayTierSelection.routeReach.disruptingHost == pinned)
  }

  /// The side-by-side corpus runs against two REAL servers on a real Mac, with no tier
  /// ladder in front of it. `bb-parity` links no server code on purpose, so the route
  /// table's declaration is checked against its corpus here instead.
  @Test("The side-by-side corpus names no route that disrupts the host")
  func sideBySideCorpusAvoidsHostDisruptingRoutes() {
    let reach = RouteReach([:], disruptingHost: RouteTable.hostDisruptingRoutes)
    for request in Corpus.readOnly {
      let route = "\(request.method.rawValue) \(request.path)"
      #expect(!reach.disruptsHost(route), "\(request.id) would act on the Mac twice")
    }
  }
}
