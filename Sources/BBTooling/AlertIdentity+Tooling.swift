//  AlertIdentity+Tooling
//  The alert sources, domains and keys BBTooling and the modules above it raise.
//
//  Declared here, beside what raises them, so that adding one rebuilds this module and its
//  dependents rather than every target that links BBCore. The rules are the ones
//  `AlertIdentity.swift` states, unchanged: each value reaches a client or a stored alert
//  exactly as spelled, so a value is never respelled, and a raise site names a constant, never
//  a string (`AlertIdentityPolicyTests`).

import BBCore

extension Subsystem {
  /// The managed tools' errors' domain.
  package static let tools = Subsystem(rawValue: "Tools")
  /// The managed tools' alerts; `tools` is their errors' domain.
  package static let programs = Subsystem(rawValue: "Programs")
  /// The tool install and bookkeeping alerts' diagnostics: a third spelling, which the v2
  /// alert's `diagnostics` text has always carried.
  package static let toolDiagnostics = Subsystem(rawValue: "tools")
}

extension AlertKey {
  // Managed tools. Per tool, and per version where a newer one is a new notice.
  package static func toolInstall(_ tool: String) -> AlertKey {
    AlertKey(rawValue: "tool.install.\(tool)")
  }
  package static func toolCopyChanged(_ tool: String, version: String) -> AlertKey {
    AlertKey(rawValue: "tool.copy-changed.\(tool).\(version)")
  }
  package static func toolUpdate(_ tool: String, version: String) -> AlertKey {
    AlertKey(rawValue: "tool.update.\(tool).\(version)")
  }
  /// The installed copy no longer passes the check that admitted it.
  package static func toolInstalledCopyChanged(_ tool: String) -> AlertKey {
    AlertKey(rawValue: "tool.installed-copy-changed.\(tool)")
  }
  package static func toolRecordUnsaved(_ tool: String) -> AlertKey {
    AlertKey(rawValue: "tool.record-unsaved.\(tool)")
  }
}
