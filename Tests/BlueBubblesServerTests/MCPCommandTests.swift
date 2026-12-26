//  MCPCommandTests
//  `mcp token create`, `list`, `grants`, `chats` and `revoke`, and `mcp stdio`: what each
//  accepts, and what each prints.
//
//  A headless install has no page to mint an access token on, so these commands are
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
    #expect(command.grants.isEmpty)
    #expect(command.lifetime == .standard)
    #expect(command.lifetime == .days(90))
    #expect(command.allowlist == nil, "no --allow-chat is no allowlist, not an empty one")
  }

  @Test("Reading is limited only beside a list of chats")
  func limitReading() throws {
    typealias Token = BlueBubblesServerCommand.MCP.Token
    #expect(
      try Token.Create.parse(["--name", "A", "--allow-chat", "c", "--limit-reading"]).limitsReading)
    #expect(throws: (any Error).self) {
      try Token.Create.parse(["--name", "A", "--limit-reading"])
    }
    #expect(try Token.Chats.parse(["1", "--allow-chat", "c"]).limitsReading == nil)
    #expect(
      try Token.Chats.parse(["1", "--allow-chat", "c", "--no-limit-reading"]).limitsReading
        == false)
    #expect(throws: (any Error).self) {
      try Token.Chats.parse(["1", "--any-chat", "--limit-reading"])
    }
  }

  @Test("create takes grants, a lifetime and an allowlist")
  func createOptions() throws {
    let command = try create([
      "--name", "Cursor", "--grant", "contacts", "--grant", "send", "--days", "30",
      "--allow-chat", "chat000000000000000001", "--allow-chat", "chat000000000000000002",
    ])
    #expect(command.grants == [.contacts, .send])
    #expect(command.lifetime == .days(30))
    #expect(command.allowlist == ["chat000000000000000001", "chat000000000000000002"])
  }

  @Test("Seeing photos is a grant of its own, named `attachments`, and never implied")
  func attachmentsGrant() throws {
    #expect(
      try create(["--name", "A", "--grant", "attachments"]).grants == [.attachments])
    #expect(
      try create(["--name", "A", "--grant", "contacts", "--grant", "send"]).grants
        == [.contacts, .send])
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
    let long = String(repeating: "a", count: MCPClientRegistry.maximumNameLength + 1)
    #expect(Parsed.refusal(base + ["--name", long]) != nil, "the registry's own limit")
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

  @Test("chats replaces a token's list, or removes it, and must be told which")
  func chats() throws {
    let base = ["mcp", "token", "chats"]
    let replace = try #require(
      try Parsed.command(
        base + [
          "7", "--allow-chat", "chat000000000000000001", "--allow-chat", "chat000000000000000002",
        ])
        as? Token.Chats)
    #expect(replace.id == 7)
    #expect(replace.allowlist == ["chat000000000000000001", "chat000000000000000002"])
    let open = try #require(try Parsed.command(base + ["7", "--any-chat"]) as? Token.Chats)
    #expect(open.allowlist == nil)

    #expect(Parsed.refusal(base + ["7"]) != nil, "neither a list nor --any-chat")
    #expect(Parsed.refusal(base + ["7", "--any-chat", "--allow-chat", "x"]) != nil, "both")
    #expect(Parsed.refusal(base + ["--any-chat"]) != nil, "no token id")
    #expect(Parsed.refusal(base + ["claude", "--any-chat"]) != nil, "an id that is not one")
  }

  @Test("What chats prints names the token and its list, never a chat")
  func chatsReport() {
    func client(
      _ chats: [String]?, _ grants: Set<MCPGrant> = [.read, .send], limitsReading: Bool = false
    ) -> MCPClientRecord {
      MCPClientRecord(
        id: 7, name: "Cursor", tokenHint: "abcdefgh", grants: grants,
        allowedChats: chats, limitsReading: limitsReading,
        createdAt: Date(timeIntervalSince1970: 0), expiresAt: nil)
    }
    #expect(
      MCPTokenReport.chatsChanged(client(["chat000000000000000001", "chat000000000000000002"]))
        == "Access token 7, \"Cursor\", may now send to: 2 chats. It may read: every chat.")
    #expect(
      MCPTokenReport.chatsChanged(client(nil))
        == "Access token 7, \"Cursor\", may now send to: any existing chat. "
        + "It may read: every chat.")
    // What it may send to is its grants' answer before its list's.
    #expect(
      MCPTokenReport.chatsChanged(client(["chat000000000000000001"], [.read], limitsReading: true))
        == "Access token 7, \"Cursor\", may now send to: nobody, without the send grant. "
        + "It may read: only 1 chat.")
    #expect(MCPTokenReport.chatsChanged(client(nil, [.read, .chats])).contains("nobody"))
    #expect(MCPTokenReport.chatsChanged(client(nil, [.read, .send, .chats])).contains("anyone"))
  }

  @Test("grants replaces what a token may do, or makes it read-only, and must be told which")
  func grants() throws {
    let base = ["mcp", "token", "grants"]
    let widen = try #require(
      try Parsed.command(base + ["7", "--grant", "send", "--grant", "contacts"]) as? Token.Grants)
    #expect(widen.id == 7)
    #expect(widen.grants == [.send, .contacts])
    let narrow = try #require(try Parsed.command(base + ["7", "--read-only"]) as? Token.Grants)
    #expect(narrow.grants.isEmpty)

    #expect(Parsed.refusal(base + ["7"]) != nil, "neither --grant nor --read-only")
    #expect(Parsed.refusal(base + ["7", "--read-only", "--grant", "send"]) != nil, "both")
    #expect(Parsed.refusal(base + ["7", "--grant", "everything"]) != nil)
    #expect(Parsed.refusal(base + ["--read-only"]) != nil, "no token id")
  }

  @Test("What grants prints says what the token may do, and when sending is switched off")
  func grantsReport() {
    let client = MCPClientRecord(
      id: 7, name: "Cursor", tokenHint: "abcdefgh", grants: [.read, .send], allowedChats: nil,
      createdAt: Date(timeIntervalSince1970: 0), expiresAt: nil)
    let off = MCPTokenReport.grantsChanged(client, fields: Self.quiet)
    #expect(off.first == "Access token 7, \"Cursor\", may now: read,send.")
    #expect(off.contains { $0.contains("Allow Sending switch is off") })
    let on = MCPTokenReport.grantsChanged(
      client, fields: MCPCommandLine.Fields(exposure: .thisMac, isSendingAllowed: true))
    #expect(on.count == 1)
  }

  @Test("stdio is a command of its own, and takes a port or a URL but not both")
  func stdio() throws {
    let help = BlueBubblesServerCommand.MCP.helpMessage(columns: 1000)
    #expect(help.contains("stdio"))
    #expect(help.contains("token"))
    #expect(try Parsed.command(["mcp", "stdio"]) is BlueBubblesServerCommand.MCP.Stdio)
    let port = try #require(
      try Parsed.command(["mcp", "stdio", "--port", "1234"]) as? BlueBubblesServerCommand.MCP.Stdio)
    #expect(port.port == 1234)
    #expect(Parsed.refusal(["mcp", "stdio", "--port", "0"]) != nil)
    #expect(
      Parsed.refusal(["mcp", "stdio", "--port", "1234", "--url", "http://127.0.0.1:1/x"]) != nil)
    // The token is never an argument: an argument is visible to every process listing.
    #expect(Parsed.refusal(["mcp", "stdio", "--token", "bbmcp_x"]) != nil)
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
    #expect(text.contains("Send to: nobody"), "it was not granted sending")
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
    id: Int64, expiresAt: Date? = nil, revokedAt: Date? = nil, allowedChats: [String]? = nil,
    limitsReading: Bool = false
  ) -> MCPClientRecord {
    MCPClientRecord(
      id: id, name: "Token \(id)", tokenHint: "abcdefgh", grants: [.read, .send],
      allowedChats: allowedChats, limitsReading: limitsReading,
      createdAt: Date(timeIntervalSince1970: 1_799_000_000),
      expiresAt: expiresAt, revokedAt: revokedAt)
  }

  @Test("list prints one tab-separated line per token under a heading, and no token")
  func listReport() {
    let lines = MCPTokenReport.list(
      [
        Self.record(id: 1, allowedChats: ["a", "b"]),
        Self.record(id: 2, expiresAt: Self.now.addingTimeInterval(-60)),
        Self.record(id: 3, revokedAt: Self.now),
        Self.record(id: 4, allowedChats: ["a"], limitsReading: true),
      ], now: Self.now)
    #expect(lines.count == 5)
    #expect(lines[4].hasSuffix("\t1\t1"), "it reads only the chat it may send to")
    #expect(lines[0].split(separator: "\t").first == "ID")
    let first = lines[1].split(separator: "\t").map(String.init)
    #expect(
      first == ["1", "Token 1", "active", "read,send", "2027-01-03", "never", "never", "2", "any"])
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
