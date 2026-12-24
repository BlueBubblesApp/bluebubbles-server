//  MCPTokenFlowTests
//  MCP access tokens in the app: the list, minting one, showing it once, and revoking it.
//
//  Driven against the real registry over an in-memory database, so what the page and setup
//  ask for is what the server stores. Three things here have no other check. The token is
//  held by exactly one object and reaches no log line: the registry is given a logger that
//  records everything, and neither the token nor the configuration built from it is in what
//  was recorded. A second press of Create cannot replace the only copy of a token. And the
//  configuration an assistant is handed is HTTP to this Mac's loopback address with a bearer
//  header, and never a command to launch.

import BBAuth
import BBBuiltIns
import BBCore
import BBDiagnostics
import BBPersistence
import BBSettings
import BBTestCore
import BBTestSupport
import Foundation
import Logging
import Testing

@testable import BlueBubblesApp
@testable import BlueBubblesAppCore

/// Every line logged through it, message and metadata flattened to text.
private final class RecordedLog: LogHandler, Sendable {
  private let stored = Locked<[String]>([])
  var lines: [String] { stored.withLock { $0 } }

  var metadata: Logger.Metadata {
    get { [:] }
    set {}
  }
  var logLevel: Logger.Level {
    get { .trace }
    set {}
  }
  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { nil }
    set {}
  }

  func log(event: LogEvent) {
    let metadata = (event.metadata ?? [:]).map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    stored.withLock { $0.append("\(event.message) \(metadata)") }
  }
}

@Suite("MCP access tokens in the app")
@MainActor
struct MCPTokenFlowTests {

  private static func registry(log: RecordedLog = RecordedLog()) throws -> MCPClientRegistry {
    MCPClientRegistry(
      store: MCPClientStore(
        database: try AppDatabase.inMemory(contributors: [MCPClientSchema.self])),
      logger: Logger(label: "test.mcp") { _ in log })
  }

  // MARK: - The model

  @Test("With no server the list is idle and a change says the server is not running")
  func noServer() async throws {
    let model = MCPClientsModel()
    #expect(try await model.clients() == nil)
    await #expect(throws: ServerNotRunning.self) {
      _ = try await model.create(MCPTokenDraft(name: "Assistant"))
    }
    await #expect(throws: ServerNotRunning.self) { try await model.revoke(id: 1) }
    await #expect(throws: ServerNotRunning.self) {
      try await model.update(1, to: MCPTokenEdit.Change(grants: [.read], allowedChats: nil))
    }
  }

  @Test("A token is minted from the draft, listed without its secret, and revoked")
  func createListRevoke() async throws {
    let model = MCPClientsModel()
    model.attach(try Self.registry())
    try await waitUntil("the follow to report the table once") { model.version >= 1 }
    #expect(try await model.clients() == [])

    var draft = MCPTokenDraft(name: "  Claude Code  ")
    draft.allowsContacts = true
    draft.lifetime = .month
    draft.allowlist.restrictsChats = true
    draft.allowlist.chats = ["chat000000000000000002", "chat000000000000000001"]
    let before = model.version
    let minted = try await model.create(draft)

    #expect(MCPAccessToken.isWellFormed(minted.token))
    #expect(minted.client.name == "Claude Code")
    #expect(minted.client.grants == [.read, .contacts])
    #expect(minted.client.allowedChats == ["chat000000000000000001", "chat000000000000000002"])
    let lifetime = try #require(minted.client.expiresAt).timeIntervalSince(minted.client.createdAt)
    #expect(lifetime == 30 * 86_400)
    try await waitUntil("the list's version to move after a mint") { model.version > before }

    let listed = try #require(try await model.clients())
    #expect(listed.map(\.id) == [minted.client.id])
    // The row carries eight characters of the token and nothing more of it.
    let body = String(minted.token.dropFirst(MCPAccessToken.prefix.count))
    #expect(listed[0].tokenHint == String(body.prefix(8)))

    let afterMint = model.version
    try await model.revoke(id: minted.client.id)
    try await waitUntil("the list's version to move after a revoke") {
      model.version > afterMint
    }
    #expect(try await model.clients()?.first?.isRevoked == true)

    await model.detach()
    #expect(try await model.clients() == nil)
  }

  /// What the registry is told when a token is minted or revoked, with who was acting.
  private final class Recorder: MCPClientAuditing, Sendable {
    let actors = Locked<[AuditActor?]>([])
    func record(_ event: MCPClientAuditEvent) {
      actors.withLock { $0.append(AuditContext.current?.actor) }
    }
  }

  @Test("The newest refusal is followed, and the follow stops on detach")
  func followsRefusals() async throws {
    let registry = try Self.registry()
    let model = MCPClientsModel()
    model.attach(registry)
    #expect(model.lastRefusal == nil)

    // Reported until heard: nothing is replayed, so one sent before the follow subscribed
    // is lost, which is the contract.
    try await waitUntil("a refusal to reach the model") {
      registry.noteRefusal(.tokenUnknown)
      return model.lastRefusal?.reason == .tokenUnknown
    }
    registry.noteRefusal(.tokenRevoked, clientID: 3)
    try await waitUntil("the newer refusal to replace it") {
      model.lastRefusal?.reason == .tokenRevoked
    }
    #expect(model.lastRefusal?.clientID == 3)

    await model.detach()
    #expect(model.lastRefusal == nil, "a stopped server's refusal outlived it")
    registry.noteRefusal(.blocked)
    // Nothing listens any more: the detach awaited the follow's end.
    await Task.yield()
    #expect(model.lastRefusal == nil)
  }

  @Test("A mint, an edit and a revoke from the app are all the operator's")
  func changesRunAsOperator() async throws {
    let recorder = Recorder()
    let registry = MCPClientRegistry(
      store: MCPClientStore(
        database: try AppDatabase.inMemory(contributors: [MCPClientSchema.self])),
      auditor: recorder)
    let model = MCPClientsModel()
    model.attach(registry)

    let minted = try await model.create(MCPTokenDraft(name: "Assistant"))
    try await model.update(
      minted.client.id,
      to: MCPTokenEdit.Change(grants: [.read, .send], allowedChats: ["chat000000000000000001"]))
    try await model.revoke(id: minted.client.id)
    await model.detach()

    let actors = recorder.actors.withLock { $0 }
    #expect(actors.count == 4, "a grant and a list changed together are two records")
    #expect(actors.allSatisfy { $0 == .operator })
  }

  // MARK: - Editing a token

  @Test("The Edit sheet opens on the token as it is and saves grants and chats together")
  func tokenEdit() async throws {
    let registry = try Self.registry()
    let model = MCPClientsModel()
    model.attach(registry)
    var draft = MCPTokenDraft(name: "Assistant")
    draft.allowsSending = true
    draft.allowlist.restrictsChats = true
    draft.allowlist.chats = ["chat000000000000000001"]
    let minted = try await model.create(draft)

    var writes = 0
    let edit = MCPTokenEdit(client: minted.client) { change, id in
      writes += 1
      try await model.update(id, to: change)
    }
    #expect(edit.draft.allowsSending)
    #expect(!edit.draft.allowsContacts)
    #expect(edit.draft.allowlist.chats == ["chat000000000000000001"])
    #expect(!edit.canSave, "an unchanged token offered a save")

    // Switched off and on again, the ticks are kept and nothing has changed.
    edit.draft.allowlist.restrictsChats = false
    #expect(edit.canSave)
    edit.draft.allowlist.restrictsChats = true
    #expect(!edit.canSave, "switching back on lost the ticks or counted as a change")

    edit.draft.allowsContacts = true
    edit.draft.allowsSending = false
    edit.draft.allowlist.chats.insert("chat000000000000000002")
    await edit.save()
    #expect(edit.isSaved)
    #expect(edit.runner.failure == nil)
    #expect(writes == 1)
    let stored = try #require(try await registry.client(id: minted.client.id))
    #expect(stored.grants == [.read, .contacts])
    #expect(stored.allowedChats == ["chat000000000000000001", "chat000000000000000002"])

    // Nothing changed: the sheet closes without a write.
    let unchanged = MCPTokenEdit(client: stored) { _, _ in writes += 1 }
    await unchanged.save()
    #expect(unchanged.isSaved)
    #expect(writes == 1)
    await model.detach()
  }

  @Test("A change the server refuses is said, and the sheet stays open")
  func tokenEditRefused() async throws {
    let registry = try Self.registry()
    let minted = try await registry.create(name: "Assistant", grants: [.read, .send])
    try await registry.revoke(id: minted.client.id)
    let edit = MCPTokenEdit(client: minted.client) { change, id in
      try await registry.update(id, grants: change.grants, allowedChats: change.allowedChats)
    }
    edit.draft.allowsContacts = true
    await edit.save()
    #expect(!edit.isSaved)
    #expect(edit.runner.failure?.contains("revoked") == true)
  }

  @Test("A row offers Edit only for a token that still works")
  func rowOffersEdit() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func row(_ grants: Set<MCPGrant>, expires: Date? = nil, revoked: Date? = nil) -> Bool {
      MCPClientRowSummary(
        MCPClientRecord(
          id: 1, name: "A", tokenHint: "abcdefgh", grants: grants, allowedChats: nil,
          createdAt: now.addingTimeInterval(-60), expiresAt: expires, revokedAt: revoked),
        now: now
      ).canEdit
    }
    #expect(row([.read]), "a read-only token can be given more")
    #expect(row([.read, .send]))
    #expect(!row([.read, .send], expires: now), "an expired token")
    #expect(!row([.read, .send], revoked: now), "a revoked token")
  }

  // MARK: - One creation

  @Test("A draft with no name is refused before the server is asked")
  func unnamedDraftIsRefused() async {
    var mints = 0
    let creation = MCPTokenCreation { _ in
      mints += 1
      throw ServerNotRunning()
    }
    #expect(!creation.canCreate)
    await creation.create()
    #expect(mints == 0)
    #expect(creation.runner.failure == MCPClientError.nameMissing.body)
    #expect(creation.minted == nil)
  }

  @Test("A second press of Create neither mints again nor replaces the only copy")
  func createsOnce() async throws {
    let model = MCPClientsModel()
    let registry = try Self.registry()
    model.attach(registry)
    let creation = MCPTokenCreation(draft: MCPTokenDraft(name: "Cursor")) {
      try await model.create($0)
    }
    #expect(creation.canCreate)
    #expect(creation.snippet(port: 1234) == nil)

    await creation.create()
    let token = try #require(creation.minted?.token)
    #expect(!creation.canCreate)

    await creation.create()
    #expect(creation.minted?.token == token)
    #expect(try await registry.clients().count == 1)
    await model.detach()
  }

  @Test("A mint the server refuses is said, and leaves nothing shown")
  func refusedMintIsReported() async {
    let creation = MCPTokenCreation(draft: MCPTokenDraft(name: "Assistant")) { _ in
      throw ServerNotRunning()
    }
    await creation.create()
    #expect(creation.minted == nil)
    #expect(creation.runner.failure == ServerNotRunning().body)
    // And it can be tried again.
    #expect(creation.canCreate)
  }

  // MARK: - The token and its configuration never reach the log

  @Test("Neither the token nor the configuration built from it is logged")
  func tokenIsNeverLogged() async throws {
    let log = RecordedLog()
    let model = MCPClientsModel()
    model.attach(try Self.registry(log: log))
    let creation = MCPTokenCreation(draft: MCPTokenDraft(name: "Claude Code")) {
      try await model.create($0)
    }
    await creation.create()
    let minted = try #require(creation.minted)
    var snippets: [String] = []
    for assistant in MCPAssistant.allCases {
      creation.assistant = assistant
      snippets.append(try #require(creation.snippet(port: 1234)))
    }
    try await model.revoke(id: minted.client.id)
    await model.detach()

    // The registry does log a mint and a revoke, so the recording is of something.
    #expect(!log.lines.isEmpty, "nothing was logged; the recording is not attached")
    let secret = String(minted.token.dropFirst(MCPAccessToken.prefix.count))
    for line in log.lines {
      #expect(!line.contains(minted.token))
      #expect(!line.contains(secret))
      #expect(!line.contains("Bearer"))
      for snippet in snippets { #expect(!line.contains(snippet)) }
    }
  }

  // MARK: - The draft

  @Test("A token always reads, and gains only what is ticked")
  func draftGrants() {
    var draft = MCPTokenDraft(name: "Assistant")
    #expect(draft.grants == [.read])
    draft.allowsContacts = true
    #expect(draft.grants == [.read, .contacts])
    draft.allowsSending = true
    #expect(draft.grants == [.read, .contacts, .send])
    draft.allowsAttachments = true
    #expect(draft.grants == [.read, .contacts, .send, .attachments])
    draft.allowsManagingChats = true
    #expect(draft.grants == Set(MCPGrant.allCases))
  }

  @Test("Managing chats is never ticked for you, and the Edit sheet starts from what is held")
  func chatsGrant() {
    #expect(!MCPTokenDraft(name: "Assistant").allowsManagingChats)
    let manager = MCPTokenEditDraft(Self.record(grants: [.read, .chats], expiresAt: nil))
    #expect(manager.allowsManagingChats)
    #expect(manager.grants == [.read, .chats])
  }

  @Test("Seeing photos is never ticked for you, and the Edit sheet starts from what is held")
  func attachmentsGrant() {
    #expect(!MCPTokenDraft(name: "Assistant").allowsAttachments)
    let viewer = MCPTokenEditDraft(Self.record(grants: [.read, .attachments], expiresAt: nil))
    #expect(viewer.allowsAttachments)
    #expect(viewer.grants == [.read, .attachments])
    let reader = MCPTokenEditDraft(Self.record(grants: [.read], expiresAt: nil))
    #expect(!reader.allowsAttachments)
    #expect(MCPClientRowSummary.word(for: .attachments) == "attachments")
  }

  @Test("The lifetime offered first is the server's ninety days")
  func draftLifetime() {
    #expect(MCPTokenDraft().lifetime == .quarter)
    #expect(MCPTokenLifetimeChoice.standard.lifetime == MCPTokenLifetime.standard)
    #expect(MCPTokenLifetimeChoice.quarter.lifetime == .days(90))
    #expect(MCPTokenLifetimeChoice.never.lifetime == .never)
    #expect(MCPTokenLifetimeChoice.standard.title == "90 days")
  }

  @Test("No restriction is no allowlist; a restriction with nothing ticked allows no chat")
  func draftAllowlist() {
    var draft = MCPTokenDraft(name: "Assistant")
    draft.allowlist.chats = ["b", "a"]
    #expect(draft.allowedChats == nil, "ticks kept while the restriction is off were sent")
    draft.allowlist.restrictsChats = true
    #expect(draft.allowedChats == ["a", "b"])
    draft.allowlist.chats = []
    #expect(draft.allowedChats == [])
    #expect(draft.allowlist.confinesReading, "a new list left every chat readable")
    draft.allowlist.restrictsChats = false
    #expect(!draft.allowlist.confinesReading)
  }

  @Test("A name is required and bounded as the server bounds it")
  func draftName() {
    #expect(MCPTokenDraft(name: "   ").problem == MCPClientError.nameMissing.body)
    #expect(MCPTokenDraft(name: "Assistant").problem == nil)
    let long = String(repeating: "a", count: MCPClientRegistry.maximumNameLength + 1)
    #expect(MCPTokenDraft(name: long).canCreate == false)
    #expect(MCPTokenDraft.firstToken.canCreate)
    // Setup's token reads, and nothing more: not contacts, not sending, not photos.
    #expect(MCPTokenDraft.firstToken.grants == [.read])
  }

  @Test("The send grant's note says whether the switch it also needs is on")
  func sendingNote() {
    #expect(MCPTokenDraft.sendingNote(isSendingAllowed: false).contains("does nothing until"))
    #expect(MCPTokenDraft.sendingNote(isSendingAllowed: false).contains("Allow Sending"))
    #expect(MCPTokenDraft.sendingNote(isSendingAllowed: true).contains("Allow Sending is on"))
  }

  // MARK: - The configuration

  private static let token = "bbmcp_0123456789abcdefghijklmnopqrstuvwxyzABCDEFG"

  @Test("Every HTTP configuration goes to this Mac's loopback address with a bearer header")
  func snippetContent() {
    #expect(MCPClientSnippets.endpoint(port: 1234) == "http://127.0.0.1:1234/api/v2/mcp")
    #expect(
      MCPClientSnippets.authorization(token: Self.token) == "Authorization: Bearer \(Self.token)")
    for assistant in MCPAssistant.allCases where ![.claudeDesktop, .codex].contains(assistant) {
      let snippet = MCPClientSnippets.snippet(for: assistant, port: 4321, token: Self.token)
      #expect(snippet.contains("http://127.0.0.1:4321/api/v2/mcp"), "\(assistant.title)")
      #expect(snippet.contains("Bearer \(Self.token)"), "\(assistant.title)")
      #expect(snippet.contains("Authorization"), "\(assistant.title)")
      #expect(snippet.contains("bluebubbles"), "\(assistant.title)")
      // An HTTP client is given a URL, and nothing that launches a program.
      for word in ["stdio", "\"command\"", "\"args\"", "mcp-remote", "localhost"] {
        #expect(!snippet.contains(word), "\(assistant.title) names \(word)")
      }
    }
  }

  @Test("Claude Desktop launches the bundled tool, with the token in its environment")
  func claudeDesktopSnippet() throws {
    let program = "/Applications/Blue \"Bubbles\".app/Contents/Helpers/x"
    let text = MCPClientSnippets.snippet(
      for: .claudeDesktop, port: 4321, token: Self.token, program: program)
    let root = try #require(
      try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    let servers = try #require(root["mcpServers"] as? [String: Any])
    let server = try #require(servers["bluebubbles"] as? [String: Any])
    #expect(server["command"] as? String == program, "a quote in the path broke the JSON")
    #expect(server["args"] as? [String] == ["mcp", "stdio", "--port", "4321"])
    #expect(server["env"] as? [String: String] == ["BLUEBUBBLES_MCP_TOKEN": Self.token])
    // The token goes in the environment and nowhere else, and no URL is given.
    #expect(text.components(separatedBy: Self.token).count == 2)
    #expect(!text.contains("http"))

    #expect(
      MCPClientSnippets.commandLineProgram(inApp: URL(filePath: "/Applications/BlueBubbles.app"))
        == "/Applications/BlueBubbles.app/Contents/Helpers/bluebubbles-server.app/Contents/MacOS/"
        + "bluebubbles-server")
  }

  @Test("Codex is given the address and the name of the variable holding the token")
  func codexSnippet() throws {
    let text = MCPClientSnippets.snippet(for: .codex, port: 4321, token: Self.token)
    #expect(
      text == """
        [mcp_servers.bluebubbles]
        url = "http://127.0.0.1:4321/api/v2/mcp"
        bearer_token_env_var = "BLUEBUBBLES_MCP_TOKEN"
        """)
    #expect(!text.contains(Self.token), "the token belongs in the environment, not the file")
    #expect(
      MCPClientSnippets.environmentLine(for: .codex, token: Self.token)
        == "export BLUEBUBBLES_MCP_TOKEN=\"\(Self.token)\"")
    for assistant in MCPAssistant.allCases where assistant != .codex {
      #expect(MCPClientSnippets.environmentLine(for: assistant, token: Self.token) == nil)
    }
  }

  @Test("Claude Code is a command; Cursor and VS Code are JSON that parses")
  func snippetShapes() throws {
    let claude = MCPClientSnippets.snippet(for: .claudeCode, port: 1234, token: Self.token)
    #expect(
      claude == """
        claude mcp add --transport http bluebubbles http://127.0.0.1:1234/api/v2/mcp \\
          --header "Authorization: Bearer \(Self.token)"
        """)

    func object(_ assistant: MCPAssistant) throws -> [String: Any] {
      let text = MCPClientSnippets.snippet(for: assistant, port: 1234, token: Self.token)
      return try #require(
        try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }
    func server(_ root: [String: Any], under key: String) throws -> [String: Any] {
      let servers = try #require(root[key] as? [String: Any])
      return try #require(servers["bluebubbles"] as? [String: Any])
    }

    let cursor = try server(try object(.cursor), under: "mcpServers")
    #expect(cursor["url"] as? String == "http://127.0.0.1:1234/api/v2/mcp")
    #expect(
      (cursor["headers"] as? [String: String])?["Authorization"] == "Bearer \(Self.token)")

    let code = try server(try object(.vsCode), under: "servers")
    #expect(code["type"] as? String == "http")
    #expect(code["url"] as? String == "http://127.0.0.1:1234/api/v2/mcp")
    #expect((code["headers"] as? [String: String])?["Authorization"] == "Bearer \(Self.token)")
  }

  @Test("There is a configuration for Claude Code, Codex, Cursor, VS Code and Claude Desktop")
  func assistants() {
    #expect(
      MCPAssistant.allCases.map(\.title) == [
        "Claude Code", "Codex", "Cursor", "VS Code", "Claude Desktop",
      ])
  }

  // MARK: - A row

  private static let now = Date(timeIntervalSince1970: 1_800_000_000)

  private static func record(
    grants: Set<MCPGrant> = [.read], allowedChats: [String]? = nil,
    expiresAt: Date? = now.addingTimeInterval(86_400), lastUsedAt: Date? = nil,
    revokedAt: Date? = nil
  ) -> MCPClientRecord {
    MCPClientRecord(
      id: 7, name: "Claude Code", tokenHint: "abcdefgh", grants: grants,
      allowedChats: allowedChats, createdAt: now.addingTimeInterval(-3_600),
      expiresAt: expiresAt, lastUsedAt: lastUsedAt, revokedAt: revokedAt)
  }

  @Test("A row says whether its token still works, and revoked wins over expired")
  func rowStatus() {
    #expect(MCPClientRowSummary(Self.record(), now: Self.now).status == .active)
    let lapsed = Self.record(expiresAt: Self.now.addingTimeInterval(-60))
    #expect(MCPClientRowSummary(lapsed, now: Self.now).status == .expired)
    let revoked = Self.record(
      expiresAt: Self.now.addingTimeInterval(-60), revokedAt: Self.now.addingTimeInterval(-30))
    let row = MCPClientRowSummary(revoked, now: Self.now)
    #expect(row.status == .revoked)
    #expect(!row.canRevoke)
    #expect(MCPClientRowSummary(lapsed, now: Self.now).canRevoke)
  }

  @Test("A row shows the hint, the grants and the allowlist's size, never a token")
  func rowFacts() {
    let row = MCPClientRowSummary(
      Self.record(grants: [.send, .read], allowedChats: ["a", "b"], expiresAt: nil),
      now: Self.now)
    #expect(row.hint == "bbmcp_abcdefgh…")
    #expect(row.grants == ["read", "send"])
    #expect(row.allowlist == "Reads every chat, sends to 2 chats")
    #expect(row.expires == "Does not expire")
    #expect(row.lastUsed == "Never used")
    #expect(row.facts.contains("sends to 2 chats"))
    let confined = MCPClientRecord(
      id: 1, name: "A", tokenHint: "abcdefgh", grants: [.read], allowedChats: ["a"],
      limitsReading: true, createdAt: Self.now, expiresAt: nil)
    #expect(MCPClientRowSummary(confined, now: Self.now).allowlist == "Only 1 chat")
    #expect(MCPClientRowSummary(Self.record(), now: Self.now).allowlist == nil)
    // A list that confines sending says nothing of a token that may not send.
    for (grants, words) in [
      ([.read], "Reads every chat"), ([.read, .chats], "Reads every chat, changes 1 chat"),
    ] as [(Set<MCPGrant>, String)] {
      let row = MCPClientRowSummary(
        Self.record(grants: grants, allowedChats: ["a"]), now: Self.now)
      #expect(row.allowlist == words)
    }
    #expect(MCPClientRowSummary.revokeWarning(name: "Claude Code").contains("Claude Code"))
  }

  @Test("Managing chats is not said to start one for a token kept to chosen chats")
  func managingChatsNote() {
    let open = MCPTokenDraft.managingChatsNote(isSendingAllowed: true, restrictsChats: false)
    #expect(open.contains("Text people you have no chat with"))
    let confined = MCPTokenDraft.managingChatsNote(isSendingAllowed: true, restrictsChats: true)
    #expect(!confined.contains("Text people"))
    #expect(confined.contains("cannot start a chat"))
    for restricts in [true, false] {
      #expect(
        MCPTokenDraft.managingChatsNote(isSendingAllowed: false, restrictsChats: restricts)
          .contains("until Allow Sending is on"))
    }
  }

  // MARK: - The warning

  @Test("The warning answers the reach becoming the widest, once per choice")
  func warningTrigger() {
    // The first read is not a choice: a page opened over a server already set that way.
    #expect(!MCPExposureWarning.isDue(previous: nil, current: .anywhere))
    #expect(MCPExposureWarning.isDue(previous: .thisMac, current: .anywhere))
    #expect(MCPExposureWarning.isDue(previous: .localNetwork, current: .anywhere))
    #expect(!MCPExposureWarning.isDue(previous: .anywhere, current: .anywhere))
    #expect(!MCPExposureWarning.isDue(previous: .thisMac, current: .localNetwork))
    #expect(!MCPExposureWarning.isDue(previous: .anywhere, current: .thisMac))
    #expect(MCPExposureWarning.message == MCPExposure.anywhereWarning)
    #expect(MCPExposureWarning.message.contains("until you revoke"))
    #expect(MCPExposureWarning.message.contains("allowlist"))
  }

  @Test("Choosing wherever the API is reachable raises the warning, and it can be undone")
  func warningFollowsTheField() async throws {
    let settings = SettingsModel()
    await settings.attach(try await TestSettings.store())
    let fields = MCPAccessFieldsModel(settingsModel: settings)

    await fields.read()
    #expect(fields.exposure == .thisMac, "an unset reach is this Mac only")
    #expect(!fields.isSendingAllowed)
    #expect(!fields.isWarningPresented)

    try await settings.set(
      MCPExposure.localNetwork.rawValue, forKey: MCPAccessFieldsModel.exposureKey,
      isSecret: false)
    await fields.read()
    #expect(!fields.isWarningPresented)

    try await settings.set(
      MCPExposure.anywhere.rawValue, forKey: MCPAccessFieldsModel.exposureKey, isSecret: false)
    try await settings.set("true", forKey: MCPAccessFieldsModel.allowSendingKey, isSecret: false)
    await fields.read()
    #expect(fields.isWarningPresented)
    #expect(fields.exposure == .anywhere)
    #expect(fields.isSendingAllowed)

    // Dismissed, and read again with nothing changed: it is not raised a second time.
    fields.isWarningPresented = false
    await fields.read()
    #expect(!fields.isWarningPresented)

    // The warning's other button.
    await fields.narrowExposure()
    #expect(fields.exposure == .thisMac)
    #expect(
      try await settings.string(forKey: MCPAccessFieldsModel.exposureKey)
        == MCPExposure.thisMac.rawValue)
    #expect(fields.problem == nil)

    // Chosen again: warned again, because it is a new choice.
    try await settings.set(
      MCPExposure.anywhere.rawValue, forKey: MCPAccessFieldsModel.exposureKey, isSecret: false)
    await fields.read()
    #expect(fields.isWarningPresented)
  }

  @Test("A page opened over a server already reachable from anywhere does not warn")
  func noWarningOnFirstRead() async throws {
    let settings = SettingsModel()
    await settings.attach(try await TestSettings.store())
    try await settings.set(
      MCPExposure.anywhere.rawValue, forKey: MCPAccessFieldsModel.exposureKey, isSecret: false)
    let fields = MCPAccessFieldsModel(settingsModel: settings)
    await fields.read()
    #expect(fields.exposure == .anywhere)
    #expect(!fields.isWarningPresented)
  }

  @Test("With no server the fields say why they could not be read")
  func fieldsWithNoServer() async {
    let fields = MCPAccessFieldsModel(settingsModel: SettingsModel())
    await fields.read()
    #expect(fields.problem == ServerNotRunning().body)
    #expect(fields.exposure == nil)
  }

  // MARK: - The banner

  private static func sendAlert(code: String? = MCPAlertCode.sent) -> UserAlert {
    UserAlert(
      severity: .info, title: "An AI assistant sent a message",
      body: "The assistant using the access token \"Claude Code\" sent a message in Family.",
      source: .integrations, diagnostics: Diagnostics(code: code))
  }

  @Test("A send's alert becomes a banner that says what the alert says")
  func bannerContent() throws {
    let alert = Self.sendAlert()
    let content = try #require(AlertNotification.content(for: alert))
    #expect(content.title == alert.title)
    #expect(content.body == alert.body)
    #expect(content.body.contains("Claude Code"))
    #expect(content.body.contains("Family"))
    // One banner per send: a second send must not replace the first.
    let second = try #require(AlertNotification.content(for: Self.sendAlert()))
    #expect(second.identifier != content.identifier)
  }

  @Test("No other information alert becomes a banner")
  func bannerOnlyForSends() {
    #expect(AlertNotification.content(for: Self.sendAlert(code: "proxy.down")) == nil)
    #expect(AlertNotification.content(for: Self.sendAlert(code: nil)) == nil)
  }

  @Test("A process with no bundle identifier posts nothing, and does not trap")
  func bannerNeedsABundle() {
    AlertNotification.post(for: Self.sendAlert(), bundleIdentifier: nil)
  }

  @Test("Each alert the server raises is announced once, and a seeded one never is")
  func alertsAreAnnouncedAsRaised() async throws {
    let center = AlertCenter()
    await center.raise(Self.sendAlert())
    let model = AlertsModel()
    var announced: [UserAlert] = []
    model.onRaised = { announced.append($0) }
    model.attach(center)
    try await waitUntil("the drawer to be seeded") { model.items.count == 1 }

    let fresh = Self.sendAlert()
    await center.raise(fresh)
    try await waitUntil("the new alert to arrive") { model.items.count == 2 }
    await model.detach()

    // The one that was already there when the app attached is history, not news.
    #expect(announced.map(\.id) == [fresh.id])
  }
}
