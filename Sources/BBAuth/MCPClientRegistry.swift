//  MCPClientRegistry
//  MCP access tokens: minting, listing, revoking, changing what one may do and which chats it
//  may send to, and checking one a request presents.
//
//  The one door to `mcp_client` for everything above the store: the app, the CLI and the
//  authentication scheme. A token is shown once, by `create`, and never again, because the
//  server keeps only its hash.
//
//  `verify` reads the row on every request, deliberately. That is the whole of what makes
//  "revoke" mean "stops working now", and it is one indexed lookup.
//
//  Last use is recorded through a debounce, never one write per request: how often a token is
//  presented is chosen by whoever holds it, and a write per request would let an assistant in
//  a loop turn every read it makes into a database write. The FIRST use of a token is the
//  exception, written before the request goes on: it is what the app's token list shows as an
//  assistant connecting for the first time, and a person watching for it should not wait out
//  the debounce. It is one write per token for the life of the process, failed or not, so a
//  store that refuses it does not turn the exception into a write per request.
//
//  It also reports the refusals it decides (an unknown, expired or revoked token) to
//  `refusals()`, because only here is the refused token's row known. See `MCPRefusal`.
//
//  See `docs/AUTH.md`.

import BBCore
import Foundation
import Logging

package actor MCPClientRegistry {

  /// The longest a token's name may be.
  package static let maximumNameLength = 64

  /// How long a use waits to be written, so a burst of requests is one write.
  static let useWriteInterval: Duration = .seconds(30)

  private let store: MCPClientStore
  private let clock: any BBClock
  private let logger: Logger
  /// Told of every token minted and revoked. Here rather than at each caller, so a token
  /// created from the app, the command line or a test of either is recorded by the one door
  /// all of them go through.
  private let auditor: (any MCPClientAuditing)?
  /// Uses not yet written, newest per token.
  private var pendingUses: [Int64: MCPClientStore.Use] = [:]
  /// Tokens whose first use this registry has written, or tried to. Each is written once at
  /// once and debounced from then on, whatever the row still says.
  private var firstUsesWritten: Set<Int64> = []
  private let useWriter: DrainLane
  /// The newest refusal, for a follower; see `MCPRefusal`. `.latest`, because the connect
  /// panel shows only the newest reason and a scan must not queue thousands.
  private let refusalBroadcaster = Broadcaster<MCPRefusal>(.latest)

  /// - Parameter debounceClock: what the last-use debounce waits on. A test passes one it
  ///   drives, or calls `flush()`.
  package init(
    store: MCPClientStore,
    clock: any BBClock = SystemClock(),
    debounceClock: any Clock<Duration> = ContinuousClock(),
    logger: Logger = Logger(label: "bluebubbles.auth.mcp"),
    auditor: (any MCPClientAuditing)? = nil
  ) {
    self.store = store
    self.clock = clock
    self.logger = logger
    self.auditor = auditor
    self.useWriter = DrainLane(clock: debounceClock)
  }

  // MARK: - Administration

  /// What `create` hands back: the row, and the only copy of the token there will ever be.
  package struct Minted: Sendable {
    package let token: String
    package let client: MCPClientRecord
  }

  /// Mints a token.
  ///
  /// - Parameters:
  ///   - grants: what it may do beyond reading. `.read` is always held, named or not.
  ///   - allowedChats: the only chats it may send to, or nil for no allowlist. An empty list
  ///     is kept as one: it allows no chat, which is not the same as allowing every chat.
  ///     Stored sorted and without repeats (`normalized`).
  ///   - listLimits: what that list confines. Means nothing without one.
  package func create(
    name: String,
    grants: Set<MCPGrant> = [.read],
    allowedChats: [String]? = nil,
    listLimits: MCPChatListLimits = .sending,
    lifetime: MCPTokenLifetime = .standard
  ) async throws -> Minted {
    let trimmed = try Self.validated(name: name)
    let now = clock.now
    let token = MCPAccessToken.generate()
    let client = try await store.insert(
      MCPClientStore.NewClient(
        name: trimmed,
        tokenHash: MCPAccessToken.hash(of: token),
        tokenHint: MCPAccessToken.hint(of: token),
        grants: grants.union([.read]),
        allowedChats: try allowedChats.map(Self.normalized),
        limitsReading: listLimits == .readingAndSending && allowedChats != nil,
        createdAt: now,
        expiresAt: try lifetime.expiry(from: now)))
    logger.info(
      "Created an MCP access token", metadata: ["mcp_client_id": .stringConvertible(client.id)])
    auditor?.record(.created(client))
    return Minted(token: token, client: client)
  }

  /// A token's name as a row stores it. The app's form and the command line ask this before
  /// they ask for a token, so neither has a rule of its own to fall behind this one.
  ///
  /// - Throws: `MCPClientError.nameMissing` or `.nameTooLong`.
  package static func validated(name: String) throws -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw MCPClientError.nameMissing }
    guard trimmed.count <= maximumNameLength else {
      throw MCPClientError.nameTooLong(limit: maximumNameLength)
    }
    return trimmed
  }

  /// Every token, newest first, revoked and expired ones included.
  package func clients() async throws -> [MCPClientRecord] {
    try await store.all()
  }

  /// Every token, now and after every change to the table, for a screen that lists them.
  package nonisolated func changes() -> AsyncThrowingStream<[MCPClientRecord], any Error> {
    store.changes()
  }

  /// Every refusal the endpoint reports from now on. Nothing is replayed: a follower hears
  /// what happens after it starts following.
  package nonisolated func refusals() -> AsyncStream<MCPRefusal> {
    refusalBroadcaster.stream()
  }

  /// Told by whatever turns an MCP request away: the route's stages for what is decided
  /// before the token is read, `verify` for the token itself, the endpoint for the stdio
  /// bridge. Held by no one but the followers, and never written.
  ///
  /// - Parameter clientID: the token's row, only when the token was recognized.
  package nonisolated func noteRefusal(_ reason: MCPRefusal.Reason, clientID: Int64? = nil) {
    refusalBroadcaster.send(MCPRefusal(reason: reason, clientID: clientID, at: clock.now))
  }

  package func client(id: Int64) async throws -> MCPClientRecord? {
    try await store.client(id: id)
  }

  /// Revokes a token. The next request presenting it is refused.
  ///
  /// Revoking a token that is already revoked changes nothing and records nothing: the audit
  /// log says when a token stopped working, and a second record would give it two answers.
  ///
  /// - Returns: the row as it now is, or nil when no token has that id.
  @discardableResult
  package func revoke(id: Int64) async throws -> MCPClientRecord? {
    guard let revocation = try await store.revoke(id: id, at: clock.now) else { return nil }
    if revocation.changed {
      logger.info(
        "Revoked an MCP access token", metadata: ["mcp_client_id": .stringConvertible(id)])
      auditor?.record(.revoked(id: id))
    }
    return revocation.client
  }

  // MARK: - Changing a token

  // A token's grants and its chat allowlist can change after it is minted; its name, its
  // lifetime and the token itself cannot. Each change is made in place, so the assistant
  // keeps the token it was configured with, and is in force on the token's next request:
  // the token scheme reads the row per request and the sending rules per send. A value is
  // stored in one form (grants sorted, a list sorted without repeats), so saving what is
  // already there changes nothing and records nothing. A revoked token refuses every change:
  // nothing it allows can happen any more.

  /// Replaces what a token may do beyond reading, which it always may.
  ///
  /// - Returns: the row as it now is, or nil when no token has that id.
  /// - Throws: `MCPClientError.revoked` for a revoked token.
  @discardableResult
  package func setGrants(_ grants: Set<MCPGrant>, forClient id: Int64) async throws
    -> MCPClientRecord?
  {
    try await apply(MCPClientStore.Edit(grants: grants.union([.read])), to: id)
  }

  /// Replaces the chats a token may send to, or removes its allowlist with nil. As at
  /// `create`, an empty list is kept as one: it allows no chat.
  ///
  /// - Parameter listLimits: what the list confines, or nil to leave that as it was.
  /// - Returns: the row as it now is, or nil when no token has that id.
  /// - Throws: `MCPClientError.revoked` for a revoked token.
  @discardableResult
  package func setAllowedChats(
    _ chats: [String]?, listLimits: MCPChatListLimits? = nil, forClient id: Int64
  ) async throws -> MCPClientRecord? {
    try await apply(
      MCPClientStore.Edit(
        allowedChats: .some(try chats.map(Self.normalized)),
        limitsReading: listLimits.map { $0 == .readingAndSending }), to: id)
  }

  /// Replaces a token's grants and its chat allowlist together, in one write, so an
  /// assistant never sees one changed and not the other: a send grant arriving before the
  /// list that was meant to confine it.
  ///
  /// - Returns: the row as it now is, or nil when no token has that id.
  /// - Throws: `MCPClientError.revoked` for a revoked token.
  @discardableResult
  package func update(
    _ id: Int64, grants: Set<MCPGrant>, allowedChats: [String]?,
    listLimits: MCPChatListLimits = .sending
  ) async throws -> MCPClientRecord? {
    try await apply(
      MCPClientStore.Edit(
        grants: grants.union([.read]), allowedChats: .some(try allowedChats.map(Self.normalized)),
        limitsReading: listLimits == .readingAndSending),
      to: id)
  }

  private func apply(_ edit: MCPClientStore.Edit, to id: Int64) async throws -> MCPClientRecord? {
    guard let outcome = try await store.update(id: id, edit) else { return nil }
    guard !outcome.client.isRevoked else { throw MCPClientError.revoked }
    if outcome.grantsChanged {
      logger.info(
        "Changed what an MCP access token may do",
        metadata: ["mcp_client_id": .stringConvertible(id)])
      auditor?.record(.grantsChanged(outcome.client))
    }
    if outcome.allowlistChanged {
      logger.info(
        "Changed an MCP access token's chat allowlist",
        metadata: ["mcp_client_id": .stringConvertible(id)])
      auditor?.record(.allowlistChanged(outcome.client))
    }
    return outcome.client
  }

  /// An allowlist as a row stores it: sorted, without repeats. Order means nothing to the
  /// sending rules, so one form per set of chats is what lets "unchanged" be a comparison of
  /// the stored text.
  ///
  /// - Throws: `MCPClientError.blankChat` for a blank entry, which would be stored as a list
  ///   that allows nothing and read back as one chat.
  static func normalized(_ chats: [String]) throws -> [String] {
    guard chats.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    else { throw MCPClientError.blankChat }
    return Array(Set(chats)).sorted()
  }

  // MARK: - Verification

  /// The row a presented token belongs to.
  ///
  /// - Parameter address: the resolved client address, recorded as where the token was last
  ///   used from.
  /// - Throws: `AuthenticationFailure`. An unknown, expired or revoked token is the client's
  ///   and counts toward its failure budget; a store that cannot be read is the server's and
  ///   does not. Each of the client's three is also reported to `refusals()`, with the row
  ///   for an expired or revoked one; the server's is not, as no one was refused for
  ///   anything they did.
  package func verify(token: String, from address: String?) async throws -> MCPClientRecord {
    // A value that cannot be a token is refused without a lookup.
    guard MCPAccessToken.isWellFormed(token) else {
      noteRefusal(.tokenUnknown)
      throw AuthenticationFailure.invalidCredential
    }
    let presented = MCPAccessToken.hash(of: token)
    let found: (record: MCPClientRecord, storedHash: Data)?
    do {
      found = try await store.client(tokenHash: presented)
    } catch {
      // The token may well be right; the server could not look.
      logger.error(
        "Could not read the MCP access tokens",
        metadata: ["error": .string(String(describing: error))])
      throw AuthenticationFailure.unavailable
    }
    // The lookup already matched on the hash. Comparing again in constant time costs nothing
    // and means no answer here rests on how the database compares two blobs.
    guard let found, ConstantTime.equals(found.storedHash, presented) else {
      noteRefusal(.tokenUnknown)
      throw AuthenticationFailure.invalidCredential
    }
    let id = found.record.id
    guard !found.record.isRevoked else {
      noteRefusal(.tokenRevoked, clientID: id)
      throw AuthenticationFailure.revoked
    }
    guard !found.record.isExpired(at: clock.now) else {
      noteRefusal(.tokenExpired, clientID: id)
      throw AuthenticationFailure.expired
    }

    let use = MCPClientStore.Use(at: clock.now, from: address)
    if found.record.lastUsedAt == nil, pendingUses[id] == nil, !firstUsesWritten.contains(id) {
      // Marked before the write is awaited, so a request arriving during it is debounced
      // rather than written a second time.
      firstUsesWritten.insert(id)
      await record([id: use])
    } else {
      noteUse(use, of: id)
    }
    return found.record
  }

  private func noteUse(_ use: MCPClientStore.Use, of id: Int64) {
    pendingUses[id] = use
    useWriter.markDirty(on: self, after: Self.useWriteInterval) { await $0.writeUses() }
  }

  private func writeUses() async {
    let uses = pendingUses
    pendingUses = [:]
    await record(uses)
  }

  private func record(_ uses: [Int64: MCPClientStore.Use]) async {
    do {
      try await store.recordUses(uses)
    } catch {
      // Dropped: a last-used date is a convenience for the person reading the list, and the
      // next request records a newer one.
      logger.warning(
        "Could not record when an MCP access token was last used",
        metadata: ["error": .string(String(describing: error))])
    }
  }

  /// Writes any use still waiting on the debounce. For a clean stop, and for a test.
  package func flush() async {
    await useWriter.flush()
  }
}
