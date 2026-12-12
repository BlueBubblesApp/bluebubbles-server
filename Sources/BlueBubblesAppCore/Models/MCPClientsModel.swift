//  MCPClientsModel
//  MCP access tokens: a version of the list, followed for the life of the server, and the
//  app's one door for minting and revoking one.
//
//  The table is written by paths this process does not hear about: the command line mints
//  and revokes straight into `app.db`, and the server writes a token's last use behind a
//  debounce. GRDB re-runs the read after every commit to the table, whichever path wrote
//  it, so the page needs no timer. Only that something changed is held here, never the
//  rows: the page reads through its own `ScreenModel`, so a read that fails lands where the
//  page can say so.
//
//  `create` and `revoke` each run as the operator, so neither the page nor setup can forget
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

  private let stream = OwnedTask()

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
  }

  package func detach() async {
    await stream.stop()
    registry = nil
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
        lifetime: draft.lifetime.lifetime)
    }
  }

  /// Revokes a token. The next request presenting it is refused.
  package func revoke(id: Int64) async throws {
    let registry = try registry.orServerNotRunning()
    try await asOperator { _ = try await registry.revoke(id: id) }
  }
}
