//  MCPClientRegistryTests
//  An MCP access token: what is minted, what is stored, and what is refused.
//
//  The properties here are the ones a person relies on without being able to see them: the
//  token is not in the database, a revoked one stops working on the next request, an expired
//  one stops on its own, and a damaged row never widens what a token may do.

import BBCore
import BBPersistence
import Foundation
import Testing

@testable import BBAuth

@Suite("MCP access tokens")
struct MCPClientRegistryTests {

  private func database() throws -> AppDatabase {
    try AppDatabase.inMemory(contributors: [MCPClientSchema.self])
  }

  private func registry(
    _ database: AppDatabase, clock: any BBClock = ManualClock()
  ) -> MCPClientRegistry {
    MCPClientRegistry(store: MCPClientStore(database: database), clock: clock)
  }

  private func failure(
    _ registry: MCPClientRegistry, token: String
  ) async -> AuthenticationFailure? {
    do {
      _ = try await registry.verify(token: token, from: nil)
      return nil
    } catch let failure as AuthenticationFailure {
      return failure
    } catch {
      Issue.record("verify threw \(error), which is not an AuthenticationFailure")
      return nil
    }
  }

  // MARK: - Minting

  @Test("A token is the prefix and 256 random bits, and no two are alike")
  func tokenShape() async throws {
    let registry = registry(try database())
    let first = try await registry.create(name: "First")
    let second = try await registry.create(name: "Second")

    #expect(first.token.hasPrefix("bbmcp_"))
    let body = String(first.token.dropFirst(MCPAccessToken.prefix.count))
    #expect(Base64URL.decode(body)?.count == 32)
    #expect(MCPAccessToken.isWellFormed(first.token))
    #expect(first.token != second.token)
    #expect(first.client.tokenHint == String(body.prefix(8)))
  }

  @Test("The row is found by the token's SHA-256, and holds no part of the token but its hint")
  func onlyTheHashIsStored() async throws {
    let store = MCPClientStore(database: try database())
    let minted = try await MCPClientRegistry(store: store, clock: ManualClock()).create(
      name: "Assistant")

    let hash = MCPAccessToken.hash(of: minted.token)
    #expect(hash.count == 32)
    let found = try #require(try await store.client(tokenHash: hash))
    #expect(found.storedHash == hash)
    #expect(found.record == minted.client)
    // The token itself finds nothing: it is not what the column holds.
    #expect(try await store.client(tokenHash: Data(minted.token.utf8)) == nil)

    let secret = minted.token.dropFirst(MCPAccessToken.prefix.count)
    #expect(minted.client.tokenHint.count == 8)
    #expect(secret.hasPrefix(minted.client.tokenHint))
    #expect(!minted.client.name.contains(secret))
  }

  @Test("A token is read-only unless it is granted more, and lasts ninety days")
  func defaults() async throws {
    let clock = ManualClock()
    let minted = try await registry(try database(), clock: clock).create(name: "Assistant")

    #expect(minted.client.grants == [.read])
    #expect(minted.client.scopes == [.messagesRead])
    #expect(minted.client.allowedChats == nil)
    #expect(minted.client.expiresAt == clock.now.addingTimeInterval(90 * 86_400))
  }

  @Test("Every token reads, whatever it was created with")
  func readIsAlwaysHeld() async throws {
    let minted = try await registry(try database()).create(name: "Sender", grants: [.send])
    #expect(minted.client.grants == [.read, .send])
    #expect(minted.client.scopes == [.messagesRead, .messagesWrite])
  }

  @Test("Grants and the chat allowlist survive the round trip through the row")
  func rowRoundTrip() async throws {
    let database = try database()
    let registry = registry(database)
    let chats = ["any;-;someone@example.com", "any;+;chat000000000000000001"]
    let minted = try await registry.create(
      name: "  Everything  ", grants: [.contacts, .send], allowedChats: chats, lifetime: .never)

    let read = try #require(try await registry.client(id: minted.client.id))
    #expect(read == minted.client)
    #expect(read.name == "Everything")
    #expect(read.grants == [.read, .contacts, .send])
    #expect(read.scopes == [.messagesRead, .contactsRead, .messagesWrite])
    // Stored sorted, so the same chats always store the same row.
    #expect(read.allowedChats == chats.sorted())
    #expect(read.expiresAt == nil)
  }

  @Test("The attachments grant is stored, read back and carried as attachments:read")
  func attachmentsRoundTrip() async throws {
    let registry = registry(try database())
    let minted = try await registry.create(name: "Viewer", grants: [.attachments])
    let read = try #require(try await registry.client(id: minted.client.id))
    #expect(read.grants == [.read, .attachments])
    #expect(read.scopes == [.messagesRead, .attachmentsRead])
    #expect(MCPGrant(scopeName: "attachments:read") == .attachments)
  }

  @Test("The chats grant is stored, read back and carried as chats:write")
  func chatsRoundTrip() async throws {
    let registry = registry(try database())
    let minted = try await registry.create(name: "Manager", grants: [.chats])
    let read = try #require(try await registry.client(id: minted.client.id))
    #expect(read.grants == [.read, .chats])
    #expect(read.scopes == [.messagesRead, .chatsWrite])
    #expect(MCPGrant(scopeName: "chats:write") == .chats)
    // In the order they were added, so an older row stores its grants as it always did.
    #expect(MCPGrant.allCases == [.read, .contacts, .send, .attachments, .chats])
  }

  @Test("An empty allowlist stays an allowlist that allows nothing")
  func emptyAllowlistIsNotAbsent() async throws {
    let registry = registry(try database())
    let minted = try await registry.create(name: "Nobody", grants: [.send], allowedChats: [])
    let read = try #require(try await registry.client(id: minted.client.id))
    #expect(read.allowedChats == [])
  }

  @Test("A blank chat id is refused by every way of storing a list")
  func blankChat() async throws {
    let registry = registry(try database())
    let id = try await registry.create(name: "Assistant", allowedChats: ["a"]).client.id
    await #expect(throws: MCPClientError.blankChat) {
      _ = try await registry.create(name: "Other", allowedChats: ["a", " "])
    }
    await #expect(throws: MCPClientError.blankChat) {
      _ = try await registry.setAllowedChats([""], forClient: id)
    }
    await #expect(throws: MCPClientError.blankChat) {
      _ = try await registry.update(id, grants: [.read, .send], allowedChats: ["\n"])
    }
    let kept = try await registry.clients()
    #expect(kept.map(\.allowedChats) == [["a"]], "a refused list changed something")
    #expect(kept.first?.grants == [.read])
  }

  @Test("A name is required and bounded, and so is a lifetime")
  func creationIsValidated() async throws {
    let registry = registry(try database())
    await #expect(throws: MCPClientError.nameMissing) {
      _ = try await registry.create(name: "   ")
    }
    await #expect(throws: MCPClientError.nameTooLong(limit: 64)) {
      _ = try await registry.create(name: String(repeating: "a", count: 65))
    }
    await #expect(throws: MCPClientError.lifetimeOutOfRange) {
      _ = try await registry.create(name: "Zero", lifetime: .days(0))
    }
    #expect(try await registry.clients().isEmpty)
  }

  // MARK: - Verification

  @Test("The minted token verifies, and yields the row it belongs to")
  func mintedTokenVerifies() async throws {
    let registry = registry(try database())
    let minted = try await registry.create(name: "Assistant", grants: [.contacts])
    let verified = try await registry.verify(token: minted.token, from: nil)
    #expect(verified.id == minted.client.id)
    #expect(verified.grants == [.read, .contacts])
  }

  @Test("An unknown token, a malformed one and the wrong prefix are all an invalid credential")
  func unknownTokensAreRefused() async throws {
    let registry = registry(try database())
    let minted = try await registry.create(name: "Assistant")

    // Well formed, and not one this server issued.
    let stranger = MCPAccessToken.generate()
    #expect(await failure(registry, token: stranger) == .invalidCredential)
    // The right token with one character changed.
    let last = minted.token.last == "A" ? "B" : "A"
    #expect(await failure(registry, token: minted.token.dropLast() + last) == .invalidCredential)
    #expect(await failure(registry, token: "a-server-password") == .invalidCredential)
    #expect(await failure(registry, token: "bbmcp_short") == .invalidCredential)
    #expect(await failure(registry, token: "") == .invalidCredential)
  }

  @Test("A revoked token is refused on the very next check, and stays listed")
  func revocationIsImmediate() async throws {
    let registry = registry(try database())
    let minted = try await registry.create(name: "Assistant")
    _ = try await registry.verify(token: minted.token, from: nil)

    let revoked = try #require(try await registry.revoke(id: minted.client.id))
    #expect(revoked.isRevoked)
    #expect(await failure(registry, token: minted.token) == .revoked)
    #expect(try await registry.clients().map(\.id) == [minted.client.id])
  }

  @Test("A revocation by one registry is seen by another over the same database")
  func revocationCrossesRegistries() async throws {
    let database = try database()
    let serving = registry(database)
    let minted = try await serving.create(name: "Assistant")
    // The command line revokes through a registry of its own while the server runs.
    try await registry(database).revoke(id: minted.client.id)
    #expect(await failure(serving, token: minted.token) == .revoked)
  }

  @Test("Revoking a token that does not exist answers nil, and a second revoke keeps the date")
  func revokeEdges() async throws {
    let clock = ManualClock()
    let registry = registry(try database(), clock: clock)
    #expect(try await registry.revoke(id: 404) == nil)

    let minted = try await registry.create(name: "Assistant")
    let first = try #require(try await registry.revoke(id: minted.client.id))
    clock.advance(by: 3600)
    let second = try #require(try await registry.revoke(id: minted.client.id))
    #expect(second.revokedAt == first.revokedAt)
  }

  /// Keeps what the registry reported, in order.
  private final class Recorder: MCPClientAuditing {
    let events = Locked<[String]>([])

    func record(_ event: MCPClientAuditEvent) {
      switch event {
      case .created: events.withLock { $0.append("created") }
      case .revoked(let id): events.withLock { $0.append("revoked \(id)") }
      case .grantsChanged(let client):
        // In the grants' own order, which is the order the audit record lists them in.
        let grants = client.grants.sorted().map(\.rawValue).joined(separator: ",")
        events.withLock { $0.append("grants \(client.id) \(grants)") }
      case .allowlistChanged(let client):
        let list = client.allowedChats.map { $0.joined(separator: ",") } ?? "any"
        events.withLock { $0.append("chats \(client.id) \(list)") }
      }
    }
  }

  @Test("A second revoke of one token is not recorded, and neither is one of no token")
  func revokeIsRecordedOnce() async throws {
    let recorder = Recorder()
    let registry = MCPClientRegistry(
      store: MCPClientStore(database: try database()), clock: ManualClock(), auditor: recorder)
    let minted = try await registry.create(name: "Assistant")
    try await registry.revoke(id: minted.client.id)
    try await registry.revoke(id: minted.client.id)
    try await registry.revoke(id: 404)
    #expect(recorder.events.value == ["created", "revoked \(minted.client.id)"])
  }

  // MARK: - Changing the chat allowlist

  @Test("A token's chats are replaced and removed in place, and the token still verifies")
  func allowlistIsChangedInPlace() async throws {
    let store = MCPClientStore(database: try database())
    let registry = MCPClientRegistry(store: store, clock: ManualClock())
    let minted = try await registry.create(
      name: "Assistant", grants: [.read, .send], allowedChats: ["chat000000000000000001"])

    let narrowed = try #require(
      try await registry.setAllowedChats(
        ["chat000000000000000002", "chat000000000000000001", "chat000000000000000002"],
        forClient: minted.client.id))
    // Sorted and without repeats, as the row stores it, and read back the same way.
    #expect(narrowed.allowedChats == ["chat000000000000000001", "chat000000000000000002"])
    #expect(try await registry.client(id: minted.client.id) == narrowed)

    let opened = try #require(try await registry.setAllowedChats(nil, forClient: minted.client.id))
    #expect(opened.allowedChats == nil)
    let closed = try #require(try await registry.setAllowedChats([], forClient: minted.client.id))
    #expect(closed.allowedChats == [], "an empty list was read as no list")

    // Nothing else on the row moved, and the token the assistant holds still works.
    #expect(closed.tokenHint == minted.client.tokenHint)
    #expect(closed.grants == minted.client.grants)
    #expect(closed.expiresAt == minted.client.expiresAt)
    #expect(try await registry.verify(token: minted.token, from: nil).id == minted.client.id)
  }

  @Test("An unchanged list is not recorded, a revoked token is refused, and no token is nil")
  func allowlistChangeEdges() async throws {
    let recorder = Recorder()
    let registry = MCPClientRegistry(
      store: MCPClientStore(database: try database()), clock: ManualClock(), auditor: recorder)
    let minted = try await registry.create(name: "Assistant", allowedChats: ["b", "a"])
    let id = minted.client.id

    try await registry.setAllowedChats(["a", "b"], forClient: id)
    try await registry.setAllowedChats(["b"], forClient: id)
    try await registry.setAllowedChats(["b", "b"], forClient: id)
    try await registry.setAllowedChats(nil, forClient: id)
    try await registry.setAllowedChats(nil, forClient: id)
    #expect(try await registry.setAllowedChats(["a"], forClient: 404) == nil)

    try await registry.revoke(id: id)
    await #expect(throws: MCPClientError.revoked) {
      try await registry.setAllowedChats(["a"], forClient: id)
    }
    // The revoked row keeps the list it had when it stopped working.
    #expect(try await registry.client(id: id)?.allowedChats == nil)
    #expect(
      recorder.events.value == [
        "created", "chats \(id) b", "chats \(id) any", "revoked \(id)",
      ])
  }

  @Test("A token's grants change in place, reading is kept, and the token still verifies")
  func grantsChangeInPlace() async throws {
    let recorder = Recorder()
    let registry = MCPClientRegistry(
      store: MCPClientStore(database: try database()), clock: ManualClock(), auditor: recorder)
    let minted = try await registry.create(name: "Assistant", allowedChats: ["a"])
    let id = minted.client.id

    let widened = try #require(try await registry.setGrants([.contacts, .send], forClient: id))
    #expect(widened.grants == [.read, .contacts, .send])
    #expect(widened.scopes == [.messagesRead, .contactsRead, .messagesWrite])
    #expect(widened.allowedChats == ["a"], "changing grants moved the allowlist")
    #expect(try await registry.verify(token: minted.token, from: nil).grants == widened.grants)

    // The same grants again record nothing; narrowing to nothing keeps reading.
    try await registry.setGrants([.read, .contacts, .send], forClient: id)
    let narrowed = try #require(try await registry.setGrants([], forClient: id))
    #expect(narrowed.grants == [.read])
    #expect(try await registry.setGrants([.send], forClient: 404) == nil)
    #expect(
      recorder.events.value == [
        "created", "grants \(id) read,contacts,send", "grants \(id) read",
      ])
  }

  @Test("Grants and chats change together, each recorded only when it moved")
  func updateChangesBoth() async throws {
    let recorder = Recorder()
    let store = MCPClientStore(database: try database())
    let registry = MCPClientRegistry(store: store, clock: ManualClock(), auditor: recorder)
    let minted = try await registry.create(name: "Assistant")
    let id = minted.client.id

    let both = try #require(
      try await registry.update(id, grants: [.send], allowedChats: ["b", "a", "a"]))
    #expect(both.grants == [.read, .send])
    #expect(both.allowedChats == ["a", "b"])
    #expect(try await registry.client(id: id) == both)

    // Only the list moves: only the list is recorded.
    try await registry.update(id, grants: [.read, .send], allowedChats: nil)
    try await registry.revoke(id: id)
    await #expect(throws: MCPClientError.revoked) {
      try await registry.setGrants([.contacts], forClient: id)
    }
    await #expect(throws: MCPClientError.revoked) {
      try await registry.update(id, grants: [], allowedChats: [])
    }
    #expect(try await registry.client(id: id)?.grants == [.read, .send])
    #expect(
      recorder.events.value == [
        "created", "grants \(id) read,send", "chats \(id) a,b", "chats \(id) any",
        "revoked \(id)",
      ])
  }

  @Test("Every grant names a scope, and by the string the MCP module is handed")
  func grantsAndScopesAgree() {
    for grant in MCPGrant.allCases {
      #expect(grant.scope.rawValue == grant.scopeName)
      #expect(MCPGrant(scopeName: grant.scope.rawValue) == grant)
    }
    // A scope no token can be granted names no grant.
    #expect(MCPGrant(scopeName: Scope.serverAdmin.rawValue) == nil)
    #expect(Set(MCPGrant.allCases.map(\.scopeName)).count == MCPGrant.allCases.count)
  }

  @Test("A token expires at its date, and one that never expires does not")
  func expiry() async throws {
    let clock = ManualClock()
    let registry = registry(try database(), clock: clock)
    let short = try await registry.create(name: "Short", lifetime: .days(1))
    let forever = try await registry.create(name: "Forever", lifetime: .never)

    clock.advance(by: 86_400 - 1)
    #expect(await failure(registry, token: short.token) == nil)
    clock.advance(by: 1)
    #expect(await failure(registry, token: short.token) == .expired)

    clock.advance(by: 86_400 * 3650)
    #expect(await failure(registry, token: forever.token) == nil)
  }

  @Test("Every refusal of a presented token counts as an attempt")
  func refusalsCount() {
    for failure in [AuthenticationFailure.invalidCredential, .revoked, .expired] {
      #expect(failure.countsAsAttempt)
    }
  }

  @Test("A store that cannot be read is the server's fault, not the client's")
  func unreadableStoreIsUnavailable() async throws {
    // No schema: the table does not exist, so the lookup throws.
    let registry = registry(try AppDatabase.inMemory())
    let failure = await failure(registry, token: MCPAccessToken.generate())
    #expect(failure == .unavailable)
    #expect(failure?.countsAsAttempt == false)
  }

  @Test("A list confines reading only when asked, and dropping the list lifts it")
  func readingLimit() async throws {
    let database = try AppDatabase.inMemory(contributors: [MCPClientSchema.self])
    let registry = MCPClientRegistry(store: MCPClientStore(database: database))
    let id = try await registry.create(
      name: "Assistant", allowedChats: ["a"], listLimits: .readingAndSending
    ).client.id
    func stored() async throws -> MCPClientRecord {
      try #require(try await registry.client(id: id))
    }
    #expect(try await stored().readableChats == ["a"])
    try await registry.setAllowedChats(["a", "b"], forClient: id)
    #expect(try await stored().readableChats == ["a", "b"], "replacing the list widened reading")
    try await registry.setAllowedChats(["a"], listLimits: .sending, forClient: id)
    #expect(try await stored().readableChats == nil)
    #expect(try await stored().allowedChats == ["a"])
    try await registry.update(
      id, grants: [.read], allowedChats: ["a"], listLimits: .readingAndSending)
    try await registry.setAllowedChats(nil, forClient: id)
    try await registry.setAllowedChats(["a"], forClient: id)
    #expect(try await stored().readableChats == nil, "a removed limit came back with a list")

    let unlisted = try await registry.create(name: "Other", listLimits: .readingAndSending)
    #expect(unlisted.client.readableChats == nil)
  }

  @Test("An allowlist that cannot be read throws, and is never read as no allowlist")
  func damagedAllowlistDoesNotWiden() throws {
    #expect(throws: (any Error).self) { try MCPClientStore.decode(chats: "not json") }
    #expect(throws: (any Error).self) { try MCPClientStore.decode(chats: "") }
    #expect(try MCPClientStore.decode(chats: nil) == nil)
    #expect(try MCPClientStore.decode(chats: "[]") == [])
    let chats = ["any;-;someone@example.com"]
    #expect(try MCPClientStore.decode(chats: try MCPClientStore.encode(chats: chats)) == chats)
  }

  @Test("A grant this build does not know is dropped, and grants nothing")
  func unknownGrantIsDropped() {
    #expect(MCPClientStore.decode(grants: "read,administer") == [.read])
    #expect(MCPClientStore.decode(grants: "") == [])
    #expect(MCPClientStore.encode(grants: [.send, .read, .contacts]) == "read,contacts,send")
  }

  // MARK: - Last use

  @Test("A first use is written at once, and the uses after it once for a burst")
  func lastUseIsDebounced() async throws {
    let database = try database()
    let clock = ManualClock()
    let registry = registry(database, clock: clock)
    let minted = try await registry.create(name: "Assistant")

    // The first use is what the app shows as an assistant connecting, so it does not wait.
    _ = try await registry.verify(token: minted.token, from: "192.0.2.10")
    let first = try #require(try await registry.client(id: minted.client.id))
    #expect(first.lastUsedAt == clock.now)
    #expect(first.lastUsedFrom == "192.0.2.10")

    clock.advance(by: 5)
    _ = try await registry.verify(token: minted.token, from: "192.0.2.20")
    clock.advance(by: 5)
    _ = try await registry.verify(token: minted.token, from: "192.0.2.30")
    // Nothing more is written while the debounce waits.
    #expect(try await registry.client(id: minted.client.id) == first)

    await registry.flush()
    let read = try #require(try await registry.client(id: minted.client.id))
    #expect(read.lastUsedAt == clock.now)
    #expect(read.lastUsedFrom == "192.0.2.30")
  }

  @Test("A first use the store refuses is tried once, and the next use waits on the debounce")
  func refusedFirstUseIsNotRetriedAtOnce() async throws {
    let database = try database()
    let registry = registry(database)
    let minted = try await registry.create(name: "Assistant")
    try await database.write { db in
      try db.execute(
        sql: """
          CREATE TRIGGER refuse_use BEFORE UPDATE OF last_used_at ON mcp_client
          BEGIN SELECT RAISE(ABORT, 'refused'); END
          """)
    }

    // The request is served: a last-used date is not worth refusing one over.
    let verified = try await registry.verify(token: minted.token, from: nil)
    #expect(verified.id == minted.client.id)
    #expect(try await registry.client(id: minted.client.id)?.lastUsedAt == nil)

    // The row still reads as never used, and the next use is still not written at once:
    // otherwise a refusing store would cost a write per request.
    try await database.write { db in try db.execute(sql: "DROP TRIGGER refuse_use") }
    _ = try await registry.verify(token: minted.token, from: nil)
    #expect(try await registry.client(id: minted.client.id)?.lastUsedAt == nil)
    await registry.flush()
    #expect(try await registry.client(id: minted.client.id)?.lastUsedAt != nil)
  }

  // MARK: - Refusals

  /// The newest refusal `stream` holds, or nil when none comes within `wait`. `verify`
  /// reports before it returns, so a refusal it owes is already there; nil ends the stream.
  private func nextRefusal(
    _ stream: AsyncStream<MCPRefusal>, wait: Duration = .seconds(5)
  ) async -> MCPRefusal? {
    try? await withTimeout(wait) {
      var iterator = stream.makeAsyncIterator()
      return await iterator.next()
    }
  }

  @Test("An unknown, revoked or expired token is reported, with its row once it was matched")
  func verifyReportsRefusals() async throws {
    let clock = ManualClock()
    let registry = registry(try database(), clock: clock)
    let revocable = try await registry.create(name: "Revocable")
    let brief = try await registry.create(name: "Brief", lifetime: .days(1))
    let refusals = registry.refusals()

    _ = await failure(registry, token: MCPAccessToken.generate())
    #expect(
      await nextRefusal(refusals) == MCPRefusal(reason: .tokenUnknown, clientID: nil, at: clock.now)
    )
    // A value that cannot be a token is one no row matches.
    _ = await failure(registry, token: "a-server-password")
    #expect(await nextRefusal(refusals)?.reason == .tokenUnknown)

    try await registry.revoke(id: revocable.client.id)
    #expect(await failure(registry, token: revocable.token) == .revoked)
    #expect(
      await nextRefusal(refusals)
        == MCPRefusal(reason: .tokenRevoked, clientID: revocable.client.id, at: clock.now))

    clock.advance(by: 86_400)
    #expect(await failure(registry, token: brief.token) == .expired)
    #expect(
      await nextRefusal(refusals)
        == MCPRefusal(reason: .tokenExpired, clientID: brief.client.id, at: clock.now))
  }

  @Test("An accepted token and an unreadable store report nothing")
  func verifyReportsOnlyTheClientsRefusals() async throws {
    let registry = registry(try database())
    let minted = try await registry.create(name: "Assistant")
    let accepted = registry.refusals()
    _ = try await registry.verify(token: minted.token, from: nil)
    #expect(await nextRefusal(accepted, wait: .milliseconds(200)) == nil)

    // The server's own failure: nobody was refused for anything they sent.
    let unreadable = self.registry(try AppDatabase.inMemory())
    let failed = unreadable.refusals()
    #expect(await failure(unreadable, token: MCPAccessToken.generate()) == .unavailable)
    #expect(await nextRefusal(failed, wait: .milliseconds(200)) == nil)
  }

  // MARK: - The scheme

  @Test("The scheme reads a bearer header and nothing else")
  func schemeReadsOnlyTheBearerHeader() async throws {
    let registry = registry(try database())
    let minted = try await registry.create(name: "Assistant", grants: [.contacts])
    let scheme = MCPTokenScheme(registry: registry)

    let principal = try #require(
      try await scheme.authenticate(
        CredentialPresentation(authorizationHeader: "Bearer \(minted.token)")))
    #expect(principal.schemeID == "mcp-token")
    #expect(principal.deviceID == DeviceID(String(minted.client.id)))
    #expect(MCPClientRecord.id(from: principal.deviceID) == minted.client.id)
    #expect(principal.scopes == [.messagesRead, .contactsRead])
    #expect(!principal.hasScope(.messagesWrite))
    #expect(!principal.hasScope(.serverAdmin))

    // A token in the query string is not a credential here: it would be in every proxy log.
    for name in ["token", "password", "guid", "access_token", "auth_token"] {
      let ignored = try await scheme.authenticate(
        CredentialPresentation(queryParameters: [name: minted.token]))
      #expect(ignored == nil, "?\(name)= was read as a credential")
    }
    #expect(try await scheme.authenticate(CredentialPresentation()) == nil)
    #expect(
      try await scheme.authenticate(
        CredentialPresentation(authorizationHeader: "Basic dXNlcjpwYXNz")) == nil)
  }

  @Test("No bearer value is reported as a missing token")
  func schemeReportsAMissingToken() async throws {
    let registry = registry(try database())
    let scheme = MCPTokenScheme(registry: registry)
    let refusals = registry.refusals()
    #expect(
      try await scheme.authenticate(CredentialPresentation(authorizationHeader: "Bearer ")) == nil)
    let refusal = await nextRefusal(refusals)
    #expect(refusal?.reason == .tokenMissing)
    #expect(refusal?.clientID == nil)
  }

  @Test("Any other bearer value is a wrong credential, the server password included")
  func schemeRefusesOtherBearerValues() async throws {
    let scheme = MCPTokenScheme(registry: registry(try database()))
    await #expect(throws: AuthenticationFailure.invalidCredential) {
      _ = try await scheme.authenticate(
        CredentialPresentation(authorizationHeader: "Bearer the-server-password"))
    }
  }
}

extension AuthenticatedPrincipal: Equatable {
  public static func == (lhs: AuthenticatedPrincipal, rhs: AuthenticatedPrincipal) -> Bool {
    lhs.deviceID == rhs.deviceID && lhs.scopes == rhs.scopes && lhs.schemeID == rhs.schemeID
  }
}
