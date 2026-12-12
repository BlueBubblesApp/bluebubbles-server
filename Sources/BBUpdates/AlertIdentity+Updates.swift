//  AlertIdentity+Updates
//  The alert sources, domains and keys BBUpdates and the modules above it raise.
//
//  Declared here, beside what raises them, so that adding one rebuilds this module and its
//  dependents rather than every target that links BBCore. The rules are the ones
//  `AlertIdentity.swift` states, unchanged: each value reaches a client or a stored alert
//  exactly as spelled, so a value is never respelled, and a raise site names a constant, never
//  a string (`AlertIdentityPolicyTests`).

import BBCore

extension Subsystem {
  /// The update errors' domain; the app's update notices are `updateAlerts`.
  package static let updates = Subsystem(rawValue: "Updates")
}
