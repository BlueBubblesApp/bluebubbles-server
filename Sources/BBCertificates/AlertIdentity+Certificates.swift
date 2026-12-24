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
  /// renewal alert's source (`tlsRenewalAlerts`) and the provisioning alerts'
  /// (`certificates`) are the same subsystem's other two spellings.
  package static let tls = Subsystem(rawValue: "TLS")
  /// The TLS certificate's provisioning alerts (`TLSProvisioning`, in BBSystem). The same
  /// subsystem as `tls`, filed under the word a person looks for.
  package static let certificates = Subsystem(rawValue: "Certificates")
  /// The certificate renewal reminder the HTTP service raises; `tls` and `certificates`
  /// are the same subsystem's other two spellings.
  package static let tlsRenewalAlerts = Subsystem(rawValue: "tls")
}

extension AlertKey {
  // TLS.
  package static let tlsKeychainRefused = AlertKey(rawValue: "tls.keychain-refused")
  package static let tlsUnreadable = AlertKey(rawValue: "tls.unreadable")
  package static let tlsAdoptionFailed = AlertKey(rawValue: "tls.adoption-failed")
  package static let tlsImportedMissing = AlertKey(rawValue: "tls.imported-missing")
  package static let tlsSelfSigned = AlertKey(rawValue: "tls.self-signed")
  package static let tlsGenerationFailed = AlertKey(rawValue: "tls.generation-failed")
  package static let tlsRenewalDue = AlertKey(rawValue: "tls.renewal_due")
}
