//  RouteCatalog
//  Every route this server can serve, in one list, with what it takes to reach each one.
//
//  `RouteTable.groups` is the v1 surface and nothing else; everything additive is
//  `AdditiveRoutes.all`, which is also the list `ServerComposition.routeGroups` mounts from.
//  A generated document has to describe both, and has to say which switch each group is
//  behind: "this endpoint exists" and "this endpoint exists if you turned on the FindMy
//  feature flag" are different claims, and a client that cannot tell them apart will report
//  a correctly-configured server as broken.
//
//  Availability is DERIVED, never declared here: from a group's `MountCondition`, and for a
//  group mounted everywhere, from the setting gates it sits behind. A second hand-written list
//  of groups and their conditions is what let a group be documented and never mounted.
//
//  See `.claude/docs/api.md`.

import BBHTTPAPI

/// What a group is gated behind.
package struct Availability: Sendable, Hashable {
  /// Machine-readable, emitted as `x-availability`.
  package let id: String
  /// One line, for the operation description.
  package let summary: String

  package init(id: String, summary: String) {
    self.id = id
    self.summary = summary
  }

  package static let always = Availability(
    id: "always",
    summary: "Always available."
  )
  package static let faceTimeSetting = Availability(
    id: "setting:facetime",
    summary: "Requires FaceTime support to be enabled. Off by default."
  )
  package static let faceTimeIncoming = Availability(
    id: "setting:facetime_incoming",
    summary: "Requires FaceTime support AND incoming-call hand-off. Both off by default."
  )
  package static let mcp = Availability(
    id: "service:mcp",
    summary: "Requires the MCP Server integration to be switched on. Off by default."
  )
  package static let findMy = Availability(
    id: "feature:findMy",
    summary: "Requires the `findMy` feature flag. Off by default."
  )
  /// Documented as development-only rather than dropped: the group still exists, and a
  /// reader who finds these paths in a development build should be told why they are not in
  /// the published surface.
  package static let findMySharing = Availability(
    id: "feature:findMyLocationSharing",
    summary: "Development builds only. Requires the `findMy` AND `findMyLocationSharing` "
      + "feature flags, both off by default; a release server has no such routes."
  )
  package static let tokenAuth = Availability(
    id: "setting:auth_mode",
    summary:
      "Registered only when `auth_mode` is not `password`. Under the default these paths 404."
  )
  package static let nonLegacyCodec = Availability(
    id: "setting:codec",
    summary: "Registered only when a non-legacy payload codec is enabled."
  )
}

package struct CatalogEntry: Sendable {
  package let group: RouteGroup
  package let availability: Availability
}

package enum RouteCatalog {

  /// Every group, v1 first, then additive in the order the router mounts them.
  ///
  /// Groups whose routes are empty are still listed: `AdditiveRoutes.security` and the
  /// FaceTime diagnostics compile to nothing outside a DEBUG build, and a release build
  /// should emit a document that says those endpoints do not exist, which it does, because
  /// the emitter skips empty groups rather than this list pretending they are present.
  package static var all: [CatalogEntry] {
    RouteTable.groups.map { CatalogEntry(group: $0, availability: .always) }
      + [CatalogEntry(group: RouteTable.landing, availability: .always)]
      + AdditiveRoutes.all.map {
        CatalogEntry(group: $0.group, availability: availability(of: $0))
      }
  }

  /// What a reader must turn on to reach `mounted`.
  ///
  /// A mount condition first, since a group that is not mounted answers nothing. A group
  /// mounted everywhere is then described by the operator switches it sits behind; a gate on
  /// what this Mac can do (Send Later) is not something to turn on, so it reads as `always`
  /// and the route's own refusal explains it.
  static func availability(of mounted: MountedGroup) -> Availability {
    switch mounted.condition {
    case .findMy: return .findMy
    case .findMyLocationSharing: return .findMySharing
    case .tokenAuth: return .tokenAuth
    case .nonLegacyCodec: return .nonLegacyCodec
    case .always:
      let gates = Set(mounted.group.gates)
      if gates.contains(.faceTimeIncomingHandoff) { return .faceTimeIncoming }
      if gates.contains(.faceTime) { return .faceTimeSetting }
      if gates.contains(.mcp) { return .mcp }
      return .always
    }
  }

  /// One route, with everything needed to describe or locate it.
  package struct Entry: Sendable {
    /// The route as the router mounts it, its group's declarations folded in.
    package let resolved: ResolvedRoute
    package let availability: Availability

    package var group: RouteGroup { resolved.group }
    package var route: RouteDefinition { resolved.route }
    /// `/api/v1/chat/:guid/message`: the router's own form, parameters and all.
    package var path: String { resolved.path }
  }

  /// Every route, flattened, in registration order.
  ///
  /// Order is preserved because it is load-bearing for matching a recorded path back to the
  /// template that would have served it: the router takes the first match, so anything
  /// reading this list has to as well.
  package static var routes: [Entry] {
    all.flatMap { entry in
      entry.group.resolvedRoutes.map { Entry(resolved: $0, availability: entry.availability) }
    }
  }
}
