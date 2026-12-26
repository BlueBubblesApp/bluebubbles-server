//  AlertIdentity+App
//  The alert sources and keys only the app raises.
//
//  Declared here, beside what raises them, so that adding one rebuilds this module and its
//  dependents rather than every target that links BBCore. The rules are the ones
//  `AlertIdentity.swift` states, unchanged: each value reaches a client or a stored alert
//  exactly as spelled, so a value is never respelled, and a raise site names a constant, never
//  a string (`AlertIdentityPolicyTests`).

import BBCore

extension Subsystem {
  /// The app's own alerts (a lock-screen failure, a relaunch notice); `app` is the domain.
  /// Lower case, because it is what the v2 alert has always carried for those raises.
  package static let appAlerts = Subsystem(rawValue: "app")
  /// The app's update notices; `updates` is the domain.
  package static let updateAlerts = Subsystem(rawValue: "updates")
}

extension AlertKey {
  // The app.
  package static let lockScreenFailed = AlertKey(rawValue: "lock-screen-failed")

  // Updates.
  package static let updateAvailable = AlertKey(rawValue: "updates.available")
  package static let updateUpToDate = AlertKey(rawValue: "updates.up-to-date")
  package static let updateFailed = AlertKey(rawValue: "updates.failed")
}
