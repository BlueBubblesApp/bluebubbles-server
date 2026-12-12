//  AlertIdentity+ServerCore
//  The alert sources, domains and keys the composition root and the app raise.
//
//  Declared here, beside what raises them, so that adding one rebuilds this module and its
//  dependents rather than every target that links BBCore. The rules are the ones
//  `AlertIdentity.swift` states, unchanged: each value reaches a client or a stored alert
//  exactly as spelled, so a value is never respelled, and a raise site names a constant, never
//  a string (`AlertIdentityPolicyTests`).

import BBCore

extension Subsystem {
  // Alert sources with no error domain of the same name: what the drawer groups by.
  package static let auditLog = Subsystem(rawValue: "Audit Log")
  /// The TLS certificate's provisioning alerts. The same subsystem as `tls`, filed under the
  /// word a person looks for.
  package static let certificates = Subsystem(rawValue: "Certificates")
  package static let launchAtLogin = Subsystem(rawValue: "Launch at Login")
  package static let permissions = Subsystem(rawValue: "Permissions")
  /// A connection method's own alert, filed under its service identifier
  /// (`app.bluebubbles.proxy.cloudflare`), which is what the v2 alert has carried for it.
  package static func service(_ identifier: String) -> Subsystem { Subsystem(rawValue: identifier) }

  // Lower-case alert sources. Each is a second spelling of a subsystem, and stays because it
  // is what the v2 alert has always carried for that raise.
  /// A restart the lifecycle could not perform.
  package static let lifecycleAlerts = Subsystem(rawValue: "lifecycle")
  /// A structural setting changed and needs a restart; `settings` is the domain.
  package static let settingsAlerts = Subsystem(rawValue: "settings")
  /// The certificate renewal reminder the HTTP service raises; `tls` and `certificates`
  /// are the same subsystem's other two spellings.
  package static let tlsRenewalAlerts = Subsystem(rawValue: "tls")

  /// The failed-restart alert's diagnostics: a third spelling, which the v2 alert's
  /// `diagnostics` text has always carried.
  package static let lifecycleDiagnostics = Subsystem(rawValue: "Lifecycle")
}

extension AlertKey {
  // The audit log.
  package static let auditForwardingFailing = AlertKey(rawValue: "audit.syslog.failing")
  package static let auditStorageFailing = AlertKey(rawValue: "audit.store.failing")

  // The HTTP service.
  package static let httpListenerStopped = AlertKey(rawValue: "http.listener-stopped")
  package static let httpBindAddressMissing = AlertKey(rawValue: "http.bind-address-missing")

  // Launch at login. Withdrawn together by the prefix.
  package static let launchAtLogin = AlertKey(rawValue: "launch-at-login.")
  package static let launchAtLoginUnsuitableLocation = AlertKey(
    rawValue: "launch-at-login.unsuitable-location")
  package static let launchAtLoginFailed = AlertKey(rawValue: "launch-at-login.failed")
  package static let launchAtLoginRequiresApproval = AlertKey(
    rawValue: "launch-at-login.requires-approval")

  // The license.
  package static let licenseNotEntitled = AlertKey(rawValue: "license.not-entitled")
  package static let licenseRevoked = AlertKey(rawValue: "license.revoked")
  package static let licenseRefused = AlertKey(rawValue: "license.refused")
  package static let licenseRefresh = AlertKey(rawValue: "license.refresh")

  // The lifecycle.
  package static let restartFailed = AlertKey(rawValue: "lifecycle.restart_failed")

  // Permissions. Every notice a grant makes untrue is one of these three.
  /// A required permission taken away.
  package static func permissionRevokedRequired(_ permission: String) -> AlertKey {
    AlertKey(rawValue: "permission.revoked.\(permission)")
  }
  /// Any other permission taken away.
  package static func permissionRevoked(_ permission: String) -> AlertKey {
    AlertKey(rawValue: "permission.\(permission)")
  }
  /// A permission nobody has been asked for.
  package static func permissionUnanswered(_ permission: String) -> AlertKey {
    AlertKey(rawValue: "permission.unanswered.\(permission)")
  }

  // The server address.
  package static let serverAddressUnpublished = AlertKey(rawValue: "server-address.unpublished")

  // Services.
  package static func service(_ identifier: String) -> AlertKey {
    AlertKey(rawValue: "service.\(identifier)")
  }
  package static let structuralSettingChanged = AlertKey(rawValue: "structural-setting-changed")

  // TLS.
  package static let tlsKeychainRefused = AlertKey(rawValue: "tls.keychain-refused")
  package static let tlsUnreadable = AlertKey(rawValue: "tls.unreadable")
  package static let tlsAdoptionFailed = AlertKey(rawValue: "tls.adoption-failed")
  package static let tlsImportedMissing = AlertKey(rawValue: "tls.imported-missing")
  package static let tlsSelfSigned = AlertKey(rawValue: "tls.self-signed")
  package static let tlsGenerationFailed = AlertKey(rawValue: "tls.generation-failed")
  package static let tlsRenewalDue = AlertKey(rawValue: "tls.renewal_due")
}
