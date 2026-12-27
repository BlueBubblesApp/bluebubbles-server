//  AlertIdentity+Auth
//  The alert sources, domains and keys BBAuth and the modules above it raise.
//
//  Declared here, beside what raises them, so that adding one rebuilds this module and its
//  dependents rather than every target that links BBCore. The rules are the ones
//  `AlertIdentity.swift` states, unchanged: each value reaches a client or a stored alert
//  exactly as spelled, so a value is never respelled, and a raise site names a constant, never
//  a string (`AlertIdentityPolicyTests`).

import BBCore

extension Subsystem {
  package static let accessControl = Subsystem(rawValue: "AccessControl")
  package static let auth = Subsystem(rawValue: "Auth")
}

extension AlertKey {
  /// One per address: a second address's block must not fold into the first's, or its
  /// unblock button is lost.
  package static func accessControlBlocked(_ address: String) -> AlertKey {
    AlertKey(rawValue: "access_control.blocked.\(address)")
  }

  /// One per list: the blocklist recovering must not withdraw the allowlist's alert.
  static func accessControlNotSaved(_ list: AccessControlList) -> AlertKey {
    AlertKey(rawValue: "access_control.not_saved.\(list.rawValue)")
  }
}
