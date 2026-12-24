//  AdditiveRoutes+FaceTime
//  Enhanced FaceTime, its development-build diagnostics, and incoming-call hand-off.
//
//  Part of `AdditiveRoutes`, whose header says what an additive route is. The order of
//  the routes inside each group is the order they register in, and is load-bearing;
//  the order the groups mount in is `AdditiveRoutes.all`, not the order of these files.

import BBAuth
import BBLicenseModel
import BBRouteContract
import Foundation

extension AdditiveRoutes {

  /// Enhanced FaceTime. Additive routes under the same `facetime` prefix as the three
  /// inherited ones (`session`/`answer`/`leave`, which stay in the default table).
  ///
  /// Mounted on every server and closed by the FaceTime switch at request time, declared once
  /// on the group. The switch applies live (turning it on injects the helper there and then),
  /// so a group mounted only when it was on at launch would go on answering 404 after it is
  /// turned on, until a restart nothing asked for. A closed switch answers the 403 naming the
  /// setting, which is the refusal a client is written to show; see `MountCondition`.
  ///
  /// `link` mints a fresh link (Flow A); `call` places a call and hands back a link (Flow B,
  /// always dials); `admit` lets a client
  /// approve a knocker; `members` reads who is in a conversation.
  package static let faceTime = RouteGroup(
    "FaceTime Enhanced", prefix: "facetime", requiring: [.faceTime],
    apiVersion: RouteTable.latestVersion,
    feature: .faceTime,
    routes: [
      .init(
        .post, "link", .facetimeGenerateLink, scope: .chatsWrite, requires: .privateAPI,
        input: FacetimeGenerateLinkInput.input, response: .facetimeGenerateLink),
      // Invalidate active links. No body → all created links; `{ "urls": [...] }` → those.
      .init(
        .delete, "link", .facetimeInvalidateLinks, scope: .chatsWrite, requires: .privateAPI,
        input: FacetimeInvalidateLinksInput.input, response: .facetimeInvalidateLinks),
      // An explicit escape hatch: end the Mac's participation in a call by UUID. The
      // inherited `leave/:call_uuid` exists too; this one takes the UUID in the body so a
      // client that has a call object can hang up without URL-encoding.
      .init(
        .post, "leave", .facetimeLeaveCall, scope: .chatsWrite, requires: .privateAPI,
        input: FacetimeLeaveCallInput.input, response: .facetimeLeaveCall),
      // Dialing has a switch of its own: it is the one FaceTime capability that reaches OUT,
      // making this Mac ring somebody else's phone on a client's say-so, so it is refusable
      // without giving up links and call control. A refusal rather than an unmounted route,
      // so a client that asks gets a reason instead of a 404 it cannot tell from an old server.
      .init(
        .post, "call", .facetimeCall, scope: .chatsWrite, requires: .privateAPI,
        requiring: [.faceTimeOutgoingCalls], input: FacetimeCallInput.input, response: .facetimeCall
      ),
      .init(
        .post, ":group_uuid/admit", .facetimeAdmit, scope: .chatsWrite, requires: .privateAPI,
        input: FacetimeAdmitInput.input, response: .facetimeAdmit),
      .init(
        .get, ":group_uuid/members", .facetimeMembers, requires: .privateAPI,
        response: .facetimeMembers),
      // Deliberately NOT `requires: .privateAPI`: the call log is a database read, so
      // recents work with no helper injected. See CallHistoryRepository.
      .init(
        .get, "recents", .facetimeRecents, input: FacetimeRecentsInput.input,
        response: .facetimeRecents),
      // Clear stray links and stuck calls. Admin-scoped: it deletes things.
      .init(
        .post, "cleanup", .facetimeCleanup, scope: .serverAdmin, requires: .privateAPI,
        input: FacetimeCleanupInput.input, response: .facetimeCleanup),
      // FaceTime's counterpart to the inherited `mac/imessage/restart`. It lives HERE, not
      // beside that route, because the default table must match the Node server's exactly;
      // a parity test enforces that, and Node has no FaceTime restart. Restarts FaceTime.app
      // with its Private API helper re-injected, so it sits behind the switch that injects
      // one, like the rest of the group.
      .init(
        .post, "restart", .facetimeRestart, scope: .serverAdmin, disruptsHost: true,
        input: FacetimeRestartInput.input, response: .facetimeRestart),
    ] + debugDiagnostics)

  // DEBUG-ONLY DIAGNOSTICS, and compiled out of a release build entirely.
  //
  // `#if DEBUG` rather than a setting or an environment variable on purpose: those are
  // runtime switches, and a runtime switch can be flipped on a production server:
  // including by whoever holds an admin token. These routes hand out raw
  // `TUConversation` internals (`debug`), report another app's UI state (`windows`) and
  // drive that app's UI (`dismiss-alert`). None of it belongs on a shipped API, so the
  // guarantee should be "not in the binary", not "off by default".
  //
  // Alert dismissal still happens in production: automatically, inside
  // `FaceTimeCleanup`, where it is recovery rather than something a client can trigger.

  /// Reachable only in a development build. See the comment above.
  static var debugDiagnostics: [RouteDefinition] {
    #if DEBUG
      return [
        .init(
          .get, ":group_uuid/debug", .facetimeDebug, requires: .privateAPI, response: .facetimeDebug
        ),
        .init(.get, "windows", .facetimeWindows, requires: .privateAPI, response: .facetimeWindows),
        .init(
          .post, "dismiss-alert", .facetimeDismissAlert,
          scope: .chatsWrite, requires: .privateAPI, input: FacetimeDismissAlertInput.input,
          response: .facetimeDismissAlert),
      ]
    #else
      return []
    #endif
  }

  /// Incoming-call hand-off (Flow C). Separate group, behind the FaceTime switch AND the
  /// hand-off switch, both checked at request time. `handoff` answers a ringing call on
  /// behalf of a client and returns a link to join by.
  ///
  /// Mounted on every server, for the reason `faceTime` is: both switches apply live, so
  /// the request is where they are decided.
  package static let faceTimeIncoming = RouteGroup(
    "FaceTime Incoming", prefix: "facetime", requiring: [.faceTime, .faceTimeIncomingHandoff],
    apiVersion: RouteTable.latestVersion,
    feature: .faceTime,
    routes: [
      .init(
        .post, "handoff/:call_uuid", .facetimeHandoff,
        scope: .chatsWrite, requires: .privateAPI, input: FacetimeHandoffInput.input,
        response: .facetimeHandoff)
    ]
  )
}
