//  AdditiveRoutes+FindMy
//  FindMy, and sharing this Mac's location through it.
//
//  Part of `AdditiveRoutes`, whose header says what an additive route is. The order of
//  the routes inside each group is the order they register in, and is load-bearing;
//  the order the groups mount in is `AdditiveRoutes.all`, not the order of these files.

import BBAuth
import BBLicenseModel
import BBRouteContract
import Foundation

extension AdditiveRoutes {

  /// FindMy device and location routes beyond the v1 surface.
  ///
  /// Under the same `icloud/findmy` prefix as the four inherited routes, which keeps a
  /// client's FindMy calls in one place, but declared here, because adding a path to
  /// `RouteTable.iCloud` would break the parity diff. Gated on `Features.findMy`.
  ///
  /// FREE, and these three are the reason the capability card cannot be sold as one thing.
  /// v1 already reads devices and friends (`RouteTable.iCloud`), and no v1 route may ever
  /// declare a tier. Everything here is the same act — finding out where people and things
  /// are — done better: `status` reports whether FindMy is usable at all, `friend/refresh`
  /// updates ONE friend where v1 could only refresh them all, and `friend/request` asks
  /// somebody to share so there is something to look at in the first place. Charging for a
  /// finer-grained version of a free call reads as taking something away.
  ///
  /// Addresses travel in the BODY rather than as path segments, deliberately. A FindMy
  /// handle is a phone number or an email (`+12025550143`, `someone@example.com`) and
  /// both need percent-encoding that clients get wrong in both directions. A body has no
  /// such trap.
  package static let findMy = RouteGroup(
    "Find My", prefix: "icloud/findmy", apiVersion: RouteTable.latestVersion,
    routes: [
      // No `requires: .privateAPI`: this is the call that TELLS a client whether the
      // Private API is usable for FindMy, so failing it when the helper is absent would
      // withhold exactly the answer being asked for.
      .init(.get, "status", .findmyStatus, response: .findmyStatus),
      .init(
        .post, "friend/refresh", .findmyRefreshFriend, requires: .privateAPI,
        input: FindmyRefreshFriendInput.input, response: .findmyRefreshFriend),
      .init(
        .post, "friend/request", .findmyRequestShare,
        scope: .messagesWrite, requires: .privateAPI, input: FindmyRequestShareInput.input,
        response: .findmyRequestShare),
    ])

  /// Sharing this Mac's location out, and **`#if DEBUG`: never in a shipped binary.**
  ///
  /// A separate group rather than two more routes in `findMy` because what they share is not
  /// a capability but a prefix: everything above READS, and everything here transmits a
  /// position to another person.
  ///
  /// **Not shipped, because the position it transmits is the Mac's.** `FindMyInterface`
  /// logs it as "Sharing this Mac's location" and that is literally all it can do — there is
  /// no call that sets a location, so a server sitting in somebody's house can share that
  /// house and nothing else, permanently. As a feature that is not much use; as an API a
  /// client can reach, it is a way to broadcast the operator's home address, and the mistake
  /// is not undone by stopping the share.
  ///
  /// `#if DEBUG` rather than leaving it behind `Features.findMyLocationSharing`, for the
  /// reason the FaceTime diagnostics and the security routes use it: a feature flag is a
  /// runtime switch, and a runtime switch can be turned on. The guarantee wanted here is
  /// "not in the binary".
  ///
  /// **The Private API side stays.** `startSharingFindMyLocation` / `stopSharingFindMyLocation`
  /// remain in the helper contract and in `FindMyInterface`, so if a way to set the shared
  /// location ever appears this is a route declaration rather than a re-implementation. The
  /// flag stays too, and still gates these in a development build.
  package static var findMySharing: RouteGroup {
    RouteGroup(
      "Find My Sharing", prefix: "icloud/findmy", apiVersion: RouteTable.latestVersion,
      routes: findMySharingRoutes
    )
  }

  /// Reachable only in a development build. See the comment above.
  static var findMySharingRoutes: [RouteDefinition] {
    #if DEBUG
      return [
        // The flag at request time as well as at mounting: these transmit someone's home
        // address, and a route that relies on not being mounted is one refactor away from
        // being reachable.
        .init(
          .post, "sharing/start", .findmyStartSharing,
          scope: .messagesWrite, requires: .privateAPI, requiring: [.findMyLocationSharing],
          input: FindmyStartSharingInput.input, response: .findmyStartSharing),
        .init(
          .post, "sharing/stop", .findmyStopSharing,
          scope: .messagesWrite, requires: .privateAPI, requiring: [.findMyLocationSharing],
          input: FindmyStopSharingInput.input, response: .findmyStopSharing),
      ]
    #else
      return []
    #endif
  }
}
