//  MCPCommandLine
//  What the `mcp token` subcommands need of the server without building one.
//
//  A headless install has no page to mint an access token on, so the command line carries
//  the same three verbs. They go straight at `app.db` through the registry the server
//  itself uses, beside a running server if there is one: the token scheme reads the row on
//  every request, so a token minted or revoked here is in force on the next one with no
//  restart. That is why these open the recovery storage, which takes no instance lock.
//
//  The registry is given the command's own audit bridge, so a token minted from a shell is
//  recorded as the operator at the command line, by the same door that records one minted
//  from the app.
//
//  It also holds the one warning the command line owes: a `--set` that opens the MCP
//  endpoint to wherever the API is reachable is answered with the sentence the app shows
//  for the same choice (`MCPExposure.anywhereWarning`).

import BBAuth
import BBBuiltIns
import BBCore
import BBPersistence
import BBSettings

package enum MCPCommandLine {

  /// The setting the service's Reachable From field is stored under.
  package static let exposureKey = BuiltInManifests.mcp.storageKey(
    for: \MCPFields.exposure)

  /// The setting the service's Allow Sending switch is stored under.
  package static let allowSendingKey = BuiltInManifests.mcp.storageKey(
    for: \MCPFields.allowSending)

  /// The registry over `database`, recording through `audit` when the audit log is on.
  package static func registry(database: AppDatabase, audit: CommandLineAudit)
    -> MCPClientRegistry
  {
    MCPClientRegistry(
      store: MCPClientStore(database: database), auditor: audit.mcpClientAuditor)
  }

  /// What the service's two fields say, as the stored configuration has them.
  package struct Fields: Sendable, Equatable {
    package let exposure: MCPExposure
    package let isSendingAllowed: Bool

    package init(exposure: MCPExposure, isSendingAllowed: Bool) {
      self.exposure = exposure
      self.isSendingAllowed = isSendingAllowed
    }
  }

  /// Reads the two fields. An unset or unreadable reach is this Mac only, the server's own
  /// rule; an unset switch is off.
  package static func fields(in settings: SettingsStore) async -> Fields {
    Fields(
      exposure: MCPExposure(rawValue: await settings.string(forKey: exposureKey) ?? "")
        ?? .thisMac,
      isSendingAllowed: Bool(loose: await settings.string(forKey: allowSendingKey) ?? "")
        ?? false)
  }

  /// The warning owed for these `--set` overrides, or nil when none opens the endpoint to
  /// wherever the API is reachable.
  package static func exposureWarning(forOverrides overrides: [String: String]) -> String? {
    guard overrides[exposureKey] == MCPExposure.anywhere.rawValue else { return nil }
    return "Warning: the MCP endpoint is reachable from wherever the API is. "
      + MCPExposure.anywhereWarning
  }
}
