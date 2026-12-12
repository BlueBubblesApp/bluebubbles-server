//  AlertIdentity+Certificates
//  The alert sources, domains and keys BBCertificates and the modules above it raise.
//
//  Declared here, beside what raises them, so that adding one rebuilds this module and its
//  dependents rather than every target that links BBCore. The rules are the ones
//  `AlertIdentity.swift` states, unchanged: each value reaches a client or a stored alert
//  exactly as spelled, so a value is never respelled, and a raise site names a constant, never
//  a string (`AlertIdentityPolicyTests`).

import BBCore

extension Subsystem {
  /// The TLS errors' domain, and the domain line of the renewal alert's diagnostics. The
  /// renewal alert's source (`tls`) and the provisioning alerts' (`Certificates`) are the same
  /// subsystem's other two spellings, raised by the composition root.
  package static let tls = Subsystem(rawValue: "TLS")
}
