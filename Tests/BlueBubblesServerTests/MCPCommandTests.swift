//  MCPCommandTests
//  `mcp token create`, `list` and `revoke`: what each accepts, and what each prints.
//
//  A headless install has no page to mint an access token on, so these three commands are
//  the only way an assistant ever connects to one. Two things about them are promises a
//  script relies on: `create` writes the token alone to standard output, so `$(…)` captures
//  exactly it, and the token appears nowhere else the command writes. Both are held here
//  against a token minted by the real registry.

import ArgumentParser
import BBAuth
import BBCore
import BBPersistence
import BlueBubblesServerCore
import Foundation
import Testing

@testable import BlueBubblesServer

@Suite("The mcp token commands")
struct MCPCommandTests {

  private typealias Token = BlueBubblesServerCommand.MCP.Token

  private func create(_ arguments: [String]) throws -> Token.Create {
    try #require(try Parsed.command(["mcp", "token", "create"] + arguments) as? Token.Create)
  }

  // MARK: - Parsing

  @Test("create needs only a name, and asks for a read-only token lasting ninety days")
  func createDefaults() throws {
    let command = try create(["--name", "Claude Code"])
    #expect(command.name == "Claude Code")
    #expect(command.grantSet == [.read])
    #expect(command.lifetime == .standard)
    #expect(command.lifetime == .days(90))
    #expect(command.allowlist == nil, "no --allow-chat is no allowlist, not an empty one")
  }

  @Test("create takes grants, a lifetime and an allowlist")
  func createOptions() throws {
    let command = try create([
      "--name", "Cursor", "--grant", "contacts", "--grant", "send", "--days", "30",
      "--allow-chat", "chat000000000000000001", "--allow-chat", "chat000000000000000002",
    ])
    #expect(command.grantSet == [.read, .contacts, .send])
    #expect(command.lifetime == .days(30))
    #expect(command.allowlist == ["chat000000000000000001", "chat000000000000000002"])
  }

  @Test("Reading is granted whether or not it is named")
  func readIsAlwaysGranted() throws {
    #expect(try create(["--name", "A", "--grant", "read"]).grantSet == [.read])
    #expect(try create(["--name", "A", "--grant", "send"]).grantSet == [.read, .send])
  }

  @Test("A token that does not expire is asked for by name")
  func noExpiry() throws {
    #expect(try create(["--name", "A", "--no-expiry"]).lifetime == .never)
  }

  @Test("create refuses what it cannot mint, before it opens anything")
  func createRefusals() {
    let base = ["mcp", "token", "create"]
    #expect(Parsed.refusal(base) != nil, "no name")
    #expect(Parsed.refusal(base + ["--name", "  "]) != nil, "a blank name")
    #expect(Parsed.refusal(base + ["--name", "A", "--grant", "everything"]) != nil)
    #expect(Parsed.refusal(base + ["--name", "A", "--days", "0"]) != nil)
    #expect(Parsed.refusal(base + ["--name", "A", "--days", "3651"]) != nil)
    #expect(Parsed.refusal(base + ["--name", "A", "--days", "ninety"]) != nil)
    #expect(Parsed.refusal(base + ["--name", "A", "--days", "30", "--no-expiry"]) != nil)
    // The design's option names, which were not built: refused, never silently dropped.
    #expect(Parsed.refusal(base + ["--name", "A", "--expires", "90d"]) != nil)
    #expect(Parsed.refusal(base + ["--name", "A", "--chat", "x"]) != nil)
  }

  @Test("list and revoke parse, and revoke needs a numeric id")
  func listAndRevoke() throws {
    #expect(try Parsed.command(["mcp", "token", "list"]) is Token.List)
    let revoke = try #require(try Parsed.command(["mcp", "token", "revoke", "7"]) as? Token.Revoke)
    #expect(revoke.id == 7)
    #expect(Parsed.refusal(["mcp", "token", "revoke"]) != nil)
    #expect(Parsed.refusal(["mcp", "token", "revoke", "claude"]) != nil)
  }

  @Test("There is no stdio subcommand: the server speaks MCP over HTTP only")
  func noStdio() {
    #expect(Parsed.refusal(["mcp", "stdio"]) != nil)
    let help = BlueBubblesServerCommand.MCP.helpMessage(columns: 1000)
    #expect(!help.contains("stdio"))
    #expect(help.contains("token"))
  }

  @Test("Each token command takes the storage options, so it reads the config a start would")
  func storageOptions() throws {
    let command = try create(["--name", "A", "--config", "/tmp/bb.yml"])
    #expect(command.storage.config == "/tmp/bb.yml")
    let list = try #require(
      try Parsed.command(["mcp", "token", "list", "--config", "/tmp/bb.yml"]) as? Token.List)
    #expect(list.storage.config == "/tmp/bb.yml")
  }

  // MARK: - What create writes

  private static func minted(
    grants: Set<MCPGrant> = [.read], allowedChats: [String]? = nil
  ) async throws -> MCPClientRegistry.Minted {
    let registry = MCPClientRegistry(
      store: MCPClientStore(
        database: try AppDatabase.inMemory(contributors: [MCPClientSchema.self])))
    return try await registry.create(
      name: "Claude Code", grants: grants, allowedChats: allowedChats)
  }

  private static let quiet = MCPCommandLine.Fields(exposure: .thisMac, isSendingAllowed: false)

  @Test("create writes the token alone to standard output, and nowhere else")
  func tokenIsPrintedOnce() async throws {
    let minted = try await Self.minted(grants: [.read, .send], allowedChats: ["a", "b"])
    let output = MCPTokenReport.creation(
      minted, fields: .init(exposure: .anywhere, isSendingAllowed: false))

    #expect(output.standardOutput == minted.token)
    #expect(MCPAccessToken.isWellFormed(output.standardOutput))

    let secret = String(minted.token.dropFirst(MCPAccessToken.prefix.count))
    #expect(!output.standardError.isEmpty)
    for line in output.standardError {
      #expect(!line.contains(minted.token))
      #expect(!line.contains(secret))
    }
  }

  @Test("create tells the person which token it made and that it is not shown again")
  func creationReport() async throws {
    let minted = try await Self.minted(grants: [.read, .contacts])
    let text = MCPTokenReport.created(minted.client, fields: Self.quiet)
      .joined(separator: "\n")
    #expect(text.contains("\"Claude Code\""))
    #expect(text.contains("access token \(minted.client.id)"))
    #expect(text.contains("read,contacts"))
    #expect(text.contains("any existing chat"))
    #expect(text.contains("not shown again"))
    #expect(!text.contains("Warning"))
    #expect(!text.contains("Note:"))
  }

  @Test("A send grant with Allow Sending off is said, since the token cannot send yet")
  func sendGrantWithoutTheSwitch() async throws {
    let minted = try await Self.minted(grants: [.read, .send], allowedChats: ["a"])
    let off = MCPTokenReport.created(minted.client, fields: Self.quiet).joined(separator: "\n")
    #expect(off.contains("Allow Sending"))
    #expect(off.contains("1 chat"))
    let on = MCPTokenReport.created(
      minted.client, fields: .init(exposure: .thisMac, isSendingAllowed: true)
    ).joined(separator: "\n")
    #expect(!on.contains("Note:"))
  }

  @Test("A token minted while the endpoint is reachable from anywhere carries the warning")
  func exposureWarningOnCreate() async throws {
    let minted = try await Self.minted()
    let text = MCPTokenReport.created(
      minted.client, fields: .init(exposure: .anywhere, isSendingAllowed: false)
    ).joined(separator: "\n")
    #expect(text.contains("Warning: " + MCPExposure.anywhereWarning))
    let local = MCPTokenReport.created(
      minted.client, fields: .init(exposure: .localNetwork, isSendingAllowed: false)
    ).joined(separator: "\n")
    #expect(!local.contains("Warning"))
  }

  // MARK: - list and revoke

  private static let now = Date(timeIntervalSince1970: 1_800_000_000)

  private static func record(
    id: Int64, expiresAt: Date? = nil, revokedAt: Date? = nil, allowedChats: [String]? = nil
  ) -> MCPClientRecord {
    MCPClientRecord(
      id: id, name: "Token \(id)", tokenHint: "abcdefgh", grants: [.read, .send],
      allowedChats: allowedChats, createdAt: Date(timeIntervalSince1970: 1_799_000_000),
      expiresAt: expiresAt, revokedAt: revokedAt)
  }

  @Test("list prints one tab-separated line per token under a heading, and no token")
  func listReport() {
    let lines = MCPTokenReport.list(
      [
        Self.record(id: 1, allowedChats: ["a", "b"]),
        Self.record(id: 2, expiresAt: Self.now.addingTimeInterval(-60)),
        Self.record(id: 3, revokedAt: Self.now),
      ], now: Self.now)
    #expect(lines.count == 4)
    #expect(lines[0].split(separator: "\t").first == "ID")
    let first = lines[1].split(separator: "\t").map(String.init)
    #expect(first == ["1", "Token 1", "active", "read,send", "2027-01-03", "never", "never", "2"])
    #expect(lines[2].contains("\texpired\t"))
    #expect(lines[2].hasSuffix("\tany"))
    #expect(lines[3].contains("\trevoked\t"))
    // The hint is the nearest thing a row has to the token, and the list does not print it.
    #expect(!lines.joined().contains("abcdefgh"))
    #expect(!lines.joined().contains(MCPAccessToken.prefix))
  }

  @Test("list says so when there are no tokens")
  func emptyList() {
    #expect(MCPTokenReport.list([], now: Self.now) == ["No access tokens."])
  }

  @Test("revoke says what it did, and says when there was nothing left to do")
  func revokeReport() {
    let record = Self.record(id: 4)
    #expect(MCPTokenReport.revoked(record, wasAlreadyRevoked: false).contains("Revoked"))
    #expect(MCPTokenReport.revoked(record, wasAlreadyRevoked: true).contains("already revoked"))
    #expect(MCPTokenCommandFailure.unknownToken(id: 9).description.contains("9"))
  }

  // MARK: - The warning a --set owes

  @Test("A --set that opens the endpoint to wherever the API is reachable is warned about")
  func exposureOverrideWarning() throws {
    let key = MCPCommandLine.exposureKey
    let warning = try #require(
      MCPCommandLine.exposureWarning(forOverrides: [key: MCPExposure.anywhere.rawValue]))
    #expect(warning.hasPrefix("Warning:"))
    #expect(warning.contains(MCPExposure.anywhereWarning))
    #expect(
      MCPCommandLine.exposureWarning(forOverrides: [key: MCPExposure.localNetwork.rawValue])
        == nil)
    #expect(MCPCommandLine.exposureWarning(forOverrides: [:]) == nil)
    #expect(MCPCommandLine.exposureWarning(forOverrides: ["socket_port": "1234"]) == nil)
  }

  @Test("The key the warning watches is one --set accepts")
  func exposureKeyIsSettable() throws {
    let command = try #require(
      try Parsed.command(["--set", "\(MCPCommandLine.exposureKey)=api"])
        as? BlueBubblesServerCommand.Serve)
    #expect(
      MCPCommandLine.exposureWarning(forOverrides: command.storage.composition.overrides) != nil)
  }
}
