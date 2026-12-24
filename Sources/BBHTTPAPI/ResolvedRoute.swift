//  ResolvedRoute
//  A route with its group's declarations folded in: what the route actually requires, which
//  switches it sits behind, the tier it needs and how long it may take.
//
//  The router enforces these and the OpenAPI document publishes them. Every reader takes the
//  resolved value rather than merging the two declarations for itself: two derivations of one
//  rule are two answers waiting to disagree, and the first place they would is a document
//  promising a timeout, a tier or an authentication mode the router does not apply. The
//  readers are `HTTPAPIBuilder`, `HandlerRegistry`, `RouteCatalog`, and the parity suites
//  through `RouteTable.mountedRoutes()`.

import BBLicenseModel
import Foundation

package struct ResolvedRoute: Sendable {
  package let group: RouteGroup
  package let route: RouteDefinition
  /// Where it mounts: `RouteTable.path(of:in:)`.
  package let path: String
  /// The group's requirements and the route's, together.
  package let requirements: RouteRequirements
  /// The switches a request must find on: the group's, then the route's, each once.
  package let gates: [RouteGate]
  /// The paid feature a request uses: of the group's and the route's, the one that needs the
  /// higher plan, so a route may raise its group's floor and never lower it.
  package let feature: PaidFeature?
  /// The plan a request must clear.
  package var tierFloor: SubscriptionTier? { feature?.minimumTier }
  /// How long the body may take to arrive: the route's, else `RouteTable.defaultRequestTimeout`.
  /// A route that takes a file already carries `RouteTable.uploadRequestTimeout` as its own.
  package let requestTimeout: Duration
  /// How long the handler may take to produce its result: the route's, else the group's, else
  /// `RouteTable.defaultResponseTimeout`.
  ///
  /// It bounds producing the `RouteResult`, NOT streaming a `.file` response, which happens
  /// after `dispatch` returns and is bounded by the client and the connection instead. That
  /// is why the thirty-minute attachment values are harmless and the thirty-second macOS
  /// group value is the one that bites: the long ones exist to avoid policing a transfer.
  package let responseTimeout: Duration

  package init(_ route: RouteDefinition, in group: RouteGroup) {
    self.group = group
    self.route = route
    self.path = RouteTable.path(of: route, in: group)
    self.requirements = group.requirements.union(route.requirements)
    var seen = Set<RouteGate>()
    self.gates = (group.gates + route.gates).filter { seen.insert($0).inserted }
    self.feature = [group.feature, route.feature].compactMap(\.self)
      .max { $0.minimumTier < $1.minimumTier }
    self.requestTimeout = route.requestTimeout ?? RouteTable.defaultRequestTimeout
    self.responseTimeout =
      route.responseTimeout ?? group.responseTimeout ?? RouteTable.defaultResponseTimeout
  }

  package var handlerID: HandlerID { route.handlerID }
  package var method: HTTPMethod { route.method }
}

extension RouteGroup {
  /// `route`, resolved against this group.
  package func resolve(_ route: RouteDefinition) -> ResolvedRoute {
    ResolvedRoute(route, in: self)
  }

  /// Every route in the group, resolved, in declaration order.
  package var resolvedRoutes: [ResolvedRoute] { routes.map(resolve) }
}

extension RouteTable {
  /// Every route of `groups`, resolved, in registration order: the order the router mounts
  /// them and the first match is taken in.
  package static func resolve(_ groups: [RouteGroup]) -> [ResolvedRoute] {
    groups.flatMap(\.resolvedRoutes)
  }
}
