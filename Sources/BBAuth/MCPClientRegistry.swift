//  MCPClientRegistry
//  MCP access tokens: minting, listing, revoking, and checking one a request presents.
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
//  a loop turn every read it makes into a database write.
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
  private let useWriter: DrainLane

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
  package func create(
    name: String,
    grants: Set<MCPGrant> = [.read],
    allowedChats: [String]? = nil,
    lifetime: MCPTokenLifetime = .standard
  ) async throws -> Minted {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw MCPClientError.nameMissing }
    guard trimmed.count <= Self.maximumNameLength else {
      throw MCPClientError.nameTooLong(limit: Self.maximumNameLength)
    }
    let now = clock.now
    let token = MCPAccessToken.generate()
    let client = try await store.insert(
      MCPClientStore.NewClient(
        name: trimmed,
        tokenHash: MCPAccessToken.hash(of: token),
        tokenHint: MCPAccessToken.hint(of: token),
        grants: grants.union([.read]),
        allowedChats: allowedChats,
        createdAt: now,
        expiresAt: try lifetime.expiry(from: now)))
    logger.info(
      "Created an MCP access token", metadata: ["mcp_client_id": .stringConvertible(client.id)])
    auditor?.record(.created(client))
    return Minted(token: token, client: client)
  }

  /// Every token, newest first, revoked and expired ones included.
  package func clients() async throws -> [MCPClientRecord] {
    try await store.all()
  }

  /// Every token, now and after every change to the table, for a screen that lists them.
  package nonisolated func changes() -> AsyncThrowingStream<[MCPClientRecord], any Error> {
    store.changes()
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

  // MARK: - Verification

  /// The row a presented token belongs to.
  ///
  /// - Parameter address: the resolved client address, recorded as where the token was last
  ///   used from.
  /// - Throws: `AuthenticationFailure`. An unknown, expired or revoked token is the client's
  ///   and counts toward its failure budget; a store that cannot be read is the server's and
  ///   does not.
  package func verify(token: String, from address: String?) async throws -> MCPClientRecord {
    // A value that cannot be a token is refused without a lookup.
    guard MCPAccessToken.isWellFormed(token) else {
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
      throw AuthenticationFailure.invalidCredential
    }
    guard !found.record.isRevoked else { throw AuthenticationFailure.revoked }
    guard !found.record.isExpired(at: clock.now) else { throw AuthenticationFailure.expired }

    noteUse(of: found.record.id, from: address)
    return found.record
  }

  private func noteUse(of id: Int64, from address: String?) {
    pendingUses[id] = MCPClientStore.Use(at: clock.now, from: address)
    useWriter.markDirty(on: self, after: Self.useWriteInterval) { await $0.writeUses() }
  }

  private func writeUses() async {
    let uses = pendingUses
    pendingUses = [:]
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
