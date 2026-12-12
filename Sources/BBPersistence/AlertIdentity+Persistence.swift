//  AlertIdentity+Persistence
//  The alert sources, domains and keys BBPersistence and the modules above it raise.
//
//  Declared here, beside what raises them, so that adding one rebuilds this module and its
//  dependents rather than every target that links BBCore. The rules are the ones
//  `AlertIdentity.swift` states, unchanged: each value reaches a client or a stored alert
//  exactly as spelled, so a value is never respelled, and a raise site names a constant, never
//  a string (`AlertIdentityPolicyTests`).

import BBCore

extension Subsystem {
  package static let database = Subsystem(rawValue: "Database")
  package static let storage = Subsystem(rawValue: "Storage")
}
