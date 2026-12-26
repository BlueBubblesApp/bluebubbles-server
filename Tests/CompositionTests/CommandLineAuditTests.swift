//  CommandLineAuditTests
//  A command that changes the server and exits is recorded, as the operator at the command line.
//
//  `clear-blocklist`, `migrate` and `import` run without building the server, so the
//  recorder the audit log service arms never existed for them: the blocklist could be cleared
//  and the configuration rewritten with nothing recorded. `source = cli` was declared and
//  documented and set by nothing.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBAudit
import BBAuth
import BBBuiltIns
import BBCore
import BBPersistence
import BBSettings
import BBTestSupport
import BlueBubblesServerCore
import Foundation
import Testing

@Suite("Command-line auditing")
struct CommandLineAuditTests {

  private func storage(auditLogOn: Bool) async throws -> (AppDatabase, SettingsStore) {
    let database = try AppDatabase.inMemory(contributors: AppSchema.contributors)
    let settings = try await TestSettings.store(database: database)
    let disabled: Set<String> = auditLogOn ? [] : [BuiltInManifests.ID.auditLog.rawValue]
    try await settings.set(
      Settings.disabledServices, to: DisabledServices(rawValue: DisabledServices(disabled).rawValue)
    )
    return (database, settings)
  }

  @Test("A setting a command writes is recorded as the operator, through the command line")
  func settingIsRecorded() async throws {
    let (database, settings) = try await storage(auditLogOn: true)
    let audit = await CommandLineAudit.begin(database: database, settings: settings)
    try await AuditContext.with(CommandLineAudit.context) {
      try await settings.set(Settings.socketPort, to: 1_234)
    }
    await audit.finish()

    let events = try await AuditRepository(database: database).page(limit: 10, offset: 0).events
    let change = try #require(events.first { $0.kind == .settingsChanged })
    #expect(change.actor == .operator)
    #expect(change.source == .cli)
    #expect(change.subject == .setting(Settings.socketPort.key))
  }

  @Test("Clearing the blocklist from the command line is recorded")
  func blocklistClearIsRecorded() async throws {
    let (database, settings) = try await storage(auditLogOn: true)
    let audit = await CommandLineAudit.begin(database: database, settings: settings)
    await AuditContext.with(CommandLineAudit.context) { audit.blocklistCleared(count: 3) }
    await audit.finish()

    let events = try await AuditRepository(database: database).page(limit: 10, offset: 0).events
    let cleared = try #require(events.first { $0.kind == .blocksCleared })
    #expect(cleared.source == .cli)
    #expect(cleared.metadata["count"] == .int(3))
  }

  @Test("A token minted and revoked from the command line is recorded as the operator's")
  func mcpTokenIsRecorded() async throws {
    let (database, settings) = try await storage(auditLogOn: true)
    let audit = await CommandLineAudit.begin(database: database, settings: settings)
    let registry = MCPCommandLine.registry(database: database, audit: audit)
    let minted = try await AuditContext.with(CommandLineAudit.context) {
      let minted = try await registry.create(name: "Assistant")
      try await registry.revoke(id: minted.client.id)
      return minted
    }
    await audit.finish()

    let events = try await AuditRepository(database: database).page(limit: 10, offset: 0).events
    for kind: AuditEventKind in [.mcpClientCreated, .mcpClientRevoked] {
      let event = try #require(events.first { $0.kind == kind }, "\(kind.rawValue)")
      #expect(event.actor == .operator)
      #expect(event.source == .cli)
    }
    // The record names the row, and holds no part of the token.
    let text = String(describing: events)
    #expect(!text.contains(String(minted.token.dropFirst(MCPAccessToken.prefix.count))))
  }

  @Test("The command line reads the MCP service's two fields as the server would")
  func mcpFieldsAreRead() async throws {
    let (_, settings) = try await storage(auditLogOn: false)
    // Unset: this Mac only, and sending off.
    #expect(
      await MCPCommandLine.fields(in: settings)
        == MCPCommandLine.Fields(exposure: .thisMac, isSendingAllowed: false))

    try await settings.set(
      MCPExposure.anywhere.rawValue, forKey: MCPCommandLine.exposureKey, isSecret: false)
    try await settings.set("true", forKey: MCPCommandLine.allowSendingKey, isSecret: false)
    #expect(
      await MCPCommandLine.fields(in: settings)
        == MCPCommandLine.Fields(exposure: .anywhere, isSendingAllowed: true))
  }

  @Test("With the audit log off, a command records nothing")
  func offRecordsNothing() async throws {
    let (database, settings) = try await storage(auditLogOn: false)
    let audit = await CommandLineAudit.begin(database: database, settings: settings)
    try await AuditContext.with(CommandLineAudit.context) {
      try await settings.set(Settings.socketPort, to: 1_234)
      audit.blocklistCleared(count: 3)
    }
    await audit.finish()
    #expect(try await AuditRepository(database: database).count() == 0)
  }
}
