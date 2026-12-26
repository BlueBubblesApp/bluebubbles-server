//  MCPTokenCreation
//  One creation of an MCP access token: the draft, the request, and the token it answers.
//
//  The page's sheet and setup's step both hold one, so the sequence is the same in both
//  places and a test drives it: refuse a draft that cannot be created, mint as the operator,
//  and keep what came back for as long as this object lives and no longer.
//
//  **The token is shown once, and that is this object's lifetime.** The server keeps only a
//  hash, so the copy held here is the only one there is. It lives in memory until the sheet
//  or the walkthrough that owns this goes away; it is never written to a setting, a
//  preference or the log, and nothing here takes a logger.

import BBAuth
import BBCore
import Observation

@MainActor
@Observable
package final class MCPTokenCreation {

  package var draft: MCPTokenDraft
  /// Which assistant the configuration below the token is written for.
  package var assistant = MCPAssistant.claudeCode

  /// The mint in flight, and why it was refused. Runs its body as the operator.
  package let runner = ActionRunner()

  /// What the server minted, once it has. Its `token` is the only copy.
  package private(set) var minted: MCPClientRegistry.Minted?

  @ObservationIgnored private let mint:
    @MainActor (MCPTokenDraft) async throws -> MCPClientRegistry.Minted

  package init(
    draft: MCPTokenDraft = MCPTokenDraft(),
    mint: @escaping @MainActor (MCPTokenDraft) async throws -> MCPClientRegistry.Minted
  ) {
    self.draft = draft
    self.mint = mint
  }

  package var canCreate: Bool { draft.canCreate && !runner.isRunning && minted == nil }

  /// Mints the token the draft describes. Does nothing once one has been minted: a second
  /// press would otherwise create a second token and replace the only copy of the first.
  package func create() async {
    guard minted == nil else { return }
    if let problem = draft.problem {
      runner.report(.failed(problem))
      return
    }
    await runner.perform {
      minted = try await mint(draft)
      return nil
    }
  }

  /// The configuration for the chosen assistant with the token filled in, or nil before a
  /// token exists.
  package func snippet(port: Int) -> String? {
    minted.map { MCPClientSnippets.snippet(for: assistant, port: port, token: $0.token) }
  }
}
