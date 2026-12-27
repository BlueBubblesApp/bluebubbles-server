//  AlertIdentity+BuiltIns
//  The alert sources, domains and keys BBBuiltIns and the modules above it raise.
//
//  Declared here, beside what raises them, so that adding one rebuilds this module and its
//  dependents rather than every target that links BBCore. The rules are the ones
//  `AlertIdentity.swift` states, unchanged: each value reaches a client or a stored alert
//  exactly as spelled, so a value is never respelled, and a raise site names a constant, never
//  a string (`AlertIdentityPolicyTests`).

import BBCore

extension Subsystem {
  /// An alert source with no error domain of the same name: what the drawer groups by.
  package static let integrations = Subsystem(rawValue: "Integrations")
}

extension AlertKey {
  // Manifests.
  package static let manifestExclusiveConflict = AlertKey(rawValue: "manifest.exclusive-conflict")
}
