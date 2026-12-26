//  CommandLineAudit
//  What a command that changes this server and exits leaves in the audit log.
//
//  The `clear-blocklist`, `migrate`, `remove-legacy-credentials`, `import` and `mcp token`
//  subcommands change blocks, settings and access tokens without building the server, and the recorder the audit log service arms
//  belongs to a built server. Run with nothing recorded, anyone with a shell could clear the
//  blocklist or rewrite the configuration and leave no trace in a log whose job is to hold
//  exactly that. So a command arms a recorder of its own when the audit log is
//  switched on, attaches the bridge the server uses for settings, and runs as the operator at
//  the command line, which is what `source = cli` means.
//
//  Switched off, it records nothing, as a server with the audit log off records nothing.

import BBAudit
import BBAuth
import BBBuiltIns
import BBCore
import BBPersistence
import BBSettings

package struct CommandLineAudit: Sendable {

  /// Who a one-shot command acts as. Applied with `AuditContext.with` at the call site.
  package static let context = AuditContext(actor: .operator, source: .cli)

  /// Nil when the audit log is switched off.
  private let recorder: AuditRecorder?

  /// Arms a recorder over `database` if the audit log is switched on in `settings`, and tells
  /// the store about it so every setting the command writes is recorded.
  package static func begin(database: AppDatabase, settings: SettingsStore) async
    -> CommandLineAudit
  {
    guard await ServiceEnablement.isEnabled(BuiltInManifests.ID.auditLog, settings: settings)
    else { return CommandLineAudit(recorder: nil) }
    let recorder = AuditRecorder()
    await recorder.arm(store: AuditRepository(database: database))
    await settings.attachAuditObserver(AuditSettingsBridge(recorder: recorder))
    return CommandLineAudit(recorder: recorder)
  }

  /// `bluebubbles-server clear-blocklist`, recorded as the server records a clear: as `blocks_cleared`.
  package func blocklistCleared(count: Int) {
    guard let recorder else { return }
    AuditAccessControlBridge(recorder: recorder).record(.blocksCleared(count: count))
  }

  /// `bluebubbles-server mcp token create` and `revoke`, recorded as the server records a
  /// token minted or revoked: by the registry, through this. Nil when the audit log is off.
  var mcpClientAuditor: (any MCPClientAuditing)? {
    recorder.map { AuditMCPClientBridge(recorder: $0) }
  }

  /// Writes what was recorded. Called before the command exits, whether or not it succeeded.
  package func finish() async {
    await recorder?.disarm()
  }
}
