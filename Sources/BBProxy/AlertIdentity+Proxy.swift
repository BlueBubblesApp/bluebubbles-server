//  AlertIdentity+Proxy
//  The alert sources, domains and keys BBProxy and the modules above it raise.
//
//  Declared here, beside what raises them, so that adding one rebuilds this module and its
//  dependents rather than every target that links BBCore. The rules are the ones
//  `AlertIdentity.swift` states, unchanged: each value reaches a client or a stored alert
//  exactly as spelled, so a value is never respelled, and a raise site names a constant, never
//  a string (`AlertIdentityPolicyTests`).

import BBCore

extension Subsystem {
  package static let proxy = Subsystem(rawValue: "Proxy")
}

extension AlertKey {
  // Connection methods. Every key one method raises is under `proxy(_:)`, which is what
  // publishing an address and stopping withdraw by.
  /// Every notice one connection method raises.
  package static func proxy(_ service: String) -> AlertKey {
    AlertKey(rawValue: "proxy/\(service)/")
  }
  /// The steps a running method is waiting on a person for.
  package static func proxySteps(_ service: String) -> AlertKey {
    AlertKey(rawValue: proxy(service).rawValue + "step/")
  }
  /// The starts a method refused for something only a person can fix.
  package static func proxyRefusals(_ service: String) -> AlertKey {
    AlertKey(rawValue: proxy(service).rawValue + "refusal/")
  }
  /// One notice under a method's prefix, named by what raised it.
  package static func proxy(_ prefix: AlertKey, _ name: String) -> AlertKey {
    AlertKey(rawValue: prefix.rawValue + name)
  }
}
