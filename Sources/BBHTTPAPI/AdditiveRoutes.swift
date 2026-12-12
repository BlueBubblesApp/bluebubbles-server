//  AdditiveRoutes
//  The routes this server serves that the reference does not: v2, declared by family.
//
//  One file per family, `AdditiveRoutes+<Family>.swift`, each an extension of this enum.
//  Which groups the router mounts, in which order and on what condition, is
//  `AdditiveRoutes.all` (`RouteMounting.swift`); declaring a group here mounts nothing.
//
//  See `.claude/docs/api.md`.

/// Routes that do not exist on the Node server.
///
/// Kept apart from `RouteTable.groups` for one reason: the parity harness diffs that table
/// against the Node route list and fails on any addition. Anything here has to be registered
/// deliberately, which is what stops "additive" from drifting into "changed".
package enum AdditiveRoutes {}
