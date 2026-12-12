//  AlertIdentity+Settings
//  The alert sources, domains and keys BBSettings and the modules above it raise.
//
//  Declared here, beside what raises them, so that adding one rebuilds this module and its
//  dependents rather than every target that links BBCore. The rules are the ones
//  `AlertIdentity.swift` states, unchanged: each value reaches a client or a stored alert
//  exactly as spelled, so a value is never respelled, and a raise site names a constant, never
//  a string (`AlertIdentityPolicyTests`).

import BBCore

extension Subsystem {
  package static let migration = Subsystem(rawValue: "Migration")
  /// Also the source of the Keychain alert the settings store raises from its error.
  package static let settings = Subsystem(rawValue: "Settings")
}
