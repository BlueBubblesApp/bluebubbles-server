//  AlertIdentity+Events
//  The alert sources, domains and keys BBEvents and the modules above it raise.
//
//  Declared here, beside what raises them, so that adding one rebuilds this module and its
//  dependents rather than every target that links BBCore. The rules are the ones
//  `AlertIdentity.swift` states, unchanged: each value reaches a client or a stored alert
//  exactly as spelled, so a value is never respelled, and a raise site names a constant, never
//  a string (`AlertIdentityPolicyTests`).

import BBCore

extension Subsystem {
  /// The webhook post error's domain. Its alert's source (`webhookAlerts`) and diagnostics
  /// domain (`webhookDiagnostics`), below, are its other two spellings.
  package static let webhooks = Subsystem(rawValue: "Webhooks")
  /// A webhook that keeps failing; `webhooks` is the domain. Lower case, because it is what
  /// the v2 alert has always carried for that raise.
  package static let webhookAlerts = Subsystem(rawValue: "webhook")
  /// The failing-webhook alert's diagnostics: a third spelling, which the v2 alert's
  /// `diagnostics` text has always carried.
  package static let webhookDiagnostics = Subsystem(rawValue: "Webhook")
}

extension AlertKey {
  // Webhooks. Per webhook row.
  package static func webhookFailure(_ id: Int64) -> AlertKey {
    AlertKey(rawValue: "webhook.failure.\(id)")
  }
}
