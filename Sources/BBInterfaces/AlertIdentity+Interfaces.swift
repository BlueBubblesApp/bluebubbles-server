//  AlertIdentity+Interfaces
//  The alert sources, domains and keys BBInterfaces and the modules above it raise.
//
//  Declared here, beside what raises them, so that adding one rebuilds this module and its
//  dependents rather than every target that links BBCore. The rules are the ones
//  `AlertIdentity.swift` states, unchanged: each value reaches a client or a stored alert
//  exactly as spelled, so a value is never respelled, and a raise site names a constant, never
//  a string (`AlertIdentityPolicyTests`).

import BBCore

extension Subsystem {
  package static let attachments = Subsystem(rawValue: "Attachments")
  package static let interfaces = Subsystem(rawValue: "Interfaces")
  /// The recurrence error's domain, which the scheduled-message service in the composition
  /// root shares.
  package static let scheduledMessages = Subsystem(rawValue: "Scheduled Messages")
}
