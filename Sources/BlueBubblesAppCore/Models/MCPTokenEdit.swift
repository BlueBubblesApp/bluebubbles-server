//  MCPTokenEdit
//  One change to an existing access token: what it may do and which chats it may use.
//
//  The Edit sheet holds one, so the sequence is asserted without a view: start from what the
//  token has, save only when something differs, and say whether the sheet may close. Both
//  halves are saved in one write (`MCPClientRegistry.update`), so a send grant never lands
//  without the list that was meant to confine it. The token itself is never here; an edit
//  leaves it as it was, which is the point of editing rather than revoking and minting.

import BBAuth
import BBCore
import Observation

/// What the Edit sheet holds.
package struct MCPTokenEditDraft: Equatable, Sendable {
  package var allowsContacts: Bool
  package var allowsAttachments: Bool
  package var allowsSending: Bool
  package var allowsManagingChats: Bool
  package var allowlist: MCPChatAllowlistDraft

  /// What the token has now.
  package init(_ client: MCPClientRecord) {
    allowsContacts = client.grants.contains(.contacts)
    allowsAttachments = client.grants.contains(.attachments)
    allowsSending = client.grants.contains(.send)
    allowsManagingChats = client.grants.contains(.chats)
    allowlist = MCPChatAllowlistDraft(client)
  }

  /// What the token may do. Reading is always held.
  package var grants: Set<MCPGrant> {
    MCPTokenDraft.grants(
      contacts: allowsContacts, attachments: allowsAttachments, sending: allowsSending,
      managingChats: allowsManagingChats)
  }
}

@MainActor
@Observable
package final class MCPTokenEdit {

  /// The change the server is asked to store.
  package struct Change: Equatable, Sendable {
    package let grants: Set<MCPGrant>
    package let allowedChats: [String]?
    package let limitsReading: Bool

    package init(grants: Set<MCPGrant>, allowedChats: [String]?, limitsReading: Bool = false) {
      self.grants = grants
      self.allowedChats = allowedChats
      self.limitsReading = limitsReading
    }

    init(_ draft: MCPTokenEditDraft) {
      self.init(
        grants: draft.grants, allowedChats: draft.allowlist.allowedChats,
        limitsReading: draft.allowlist.confinesReading)
    }
  }

  package let clientID: Int64
  package let clientName: String
  package var draft: MCPTokenEditDraft
  /// What the token had when the sheet opened, so an unchanged token is not saved.
  package let original: MCPTokenEditDraft

  /// The save in flight, and why it was refused. Runs its body as the operator.
  package let runner = ActionRunner()

  /// True once the change has been stored, which is when the sheet closes.
  package private(set) var isSaved = false

  @ObservationIgnored private let store: @MainActor (Change, Int64) async throws -> Void

  package init(
    client: MCPClientRecord,
    store: @escaping @MainActor (Change, Int64) async throws -> Void
  ) {
    clientID = client.id
    clientName = client.name
    let current = MCPTokenEditDraft(client)
    draft = current
    original = current
    self.store = store
  }

  /// What saving would store.
  package var change: Change { Change(draft) }

  /// Whether saving would change what the server stores. Ticks kept while the restriction
  /// is off are not a change: with it off, the server stores no list either way.
  package var hasChanges: Bool {
    change != Change(original)
  }

  package var canSave: Bool { hasChanges && !runner.isRunning && !isSaved }

  /// Stores the draft. Nothing to save closes the sheet without a write.
  package func save() async {
    guard hasChanges else {
      isSaved = true
      return
    }
    await runner.perform {
      try await store(change, clientID)
      isSaved = true
      return nil
    }
  }
}
