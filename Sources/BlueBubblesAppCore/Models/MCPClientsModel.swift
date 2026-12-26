//  MCPClientsModel
//  MCP access tokens: a version of the list and the endpoint's newest refusal, both followed
//  for the life of the server, and the app's one door for minting, editing and revoking one.
//
//  The table is written by paths this process does not hear about: the command line mints
//  and revokes straight into `app.db`, and the server writes a token's last use behind a
//  debounce. GRDB re-runs the read after every commit to the table, whichever path wrote
//  it, so the page needs no timer. Only that something changed is held here, never the
//  rows: the page reads through its own `ScreenModel`, so a read that fails lands where the
//  page can say so.
//
//  The refusals are a second follow on their own task, the registry's `refusals()`: only the
//  newest is kept, because the connect panel shows only the newest (`MCPRefusalHint`), and
//  nothing is replayed, so a refusal from before the app attached is never shown as news.
//
//  `create`, `update` and `revoke` each run as the operator, so neither the page nor setup can forget
//  to say who made the change; `OperatorAttributionPolicyTests` checks both.
//
//  **The token passes through here once and is never kept or logged.** `create` hands back
//  what the registry minted and holds nothing; whoever asked shows it and lets it go.

import BBAuth
import BBCore
import Foundation
import Observation

@Observable
@MainActor
package final class MCPClientsModel {

  package init() {}

  /// Bumped on every change to the token table, so the page's own read can be keyed on it.
  /// `detach` leaves it where it is: it only ever moves forward.
  package private(set) var version = 0

  /// The newest request the endpoint turned away, since the app attached; see
  /// `MCPRefusal`. Cleared on detach: a refusal from a server that has stopped is not news.
  package private(set) var lastRefusal: MCPRefusal?

  private let stream = OwnedTask()
  private let refusalStream = OwnedTask()

  /// Nil with no server, which every call answers with `ServerNotRunning`.
  @ObservationIgnored private var registry: MCPClientRegistry?

  /// Follows the table. Needs no seed: a GRDB observation's first element is the current
  /// table, so the counter moves once as soon as it attaches.
  package func attach(_ registry: MCPClientRegistry) {
    self.registry = registry
    stream.run { @MainActor [weak self] in
      await TableChangeCounter.count(named: "mcpClients", of: { registry.changes() }) {
        guard let model = self else { return false }
        model.version += 1
        return true
      }
    }
    refusalStream.run { @MainActor [weak self] in
      for await refusal in registry.refusals() {
        guard let model = self else { return }
        model.lastRefusal = refusal
      }
    }
  }

  package func detach() async {
    await stream.stop()
    await refusalStream.stop()
    registry = nil
    lastRefusal = nil
  }

  /// Every token, newest first. Nil with no server, which leaves a page idle, not failed.
  package func clients() async throws -> [MCPClientRecord]? {
    guard let registry else { return nil }
    return try await registry.clients()
  }

  // MARK: - Changes, as the operator

  /// Mints a token from what the sheet holds. The result carries the only copy of the token
  /// there will ever be.
  package func create(_ draft: MCPTokenDraft) async throws -> MCPClientRegistry.Minted {
    let registry = try registry.orServerNotRunning()
    return try await asOperator {
      try await registry.create(
        name: draft.trimmedName, grants: draft.grants, allowedChats: draft.allowedChats,
        listLimits: MCPChatListLimits(limitsReading: draft.allowlist.confinesReading),
        lifetime: draft.lifetime.lifetime)
    }
  }

  /// Replaces what a token may do and the chats it may use, together. The token itself
  /// is unchanged, so the assistant using it needs no new configuration.
  package func update(_ id: Int64, to change: MCPTokenEdit.Change) async throws {
    let registry = try registry.orServerNotRunning()
    try await asOperator {
      _ = try await registry.update(
        id, grants: change.grants, allowedChats: change.allowedChats,
        listLimits: MCPChatListLimits(limitsReading: change.limitsReading))
    }
  }

  /// Revokes a token. The next request presenting it is refused.
  package func revoke(id: Int64) async throws {
    let registry = try registry.orServerNotRunning()
    try await asOperator { _ = try await registry.revoke(id: id) }
  }
}
