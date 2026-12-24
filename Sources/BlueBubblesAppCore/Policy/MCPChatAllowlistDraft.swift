//  MCPChatAllowlistDraft
//  Which chats an access token may use, as the New Token and Edit sheets hold it.
//
//  Off the view so the rule the New Token sheet follows holds here too and is asserted: a
//  restriction switched on with nothing ticked is an allowlist of nothing, which is what the
//  server stores and enforces and is not the same as no allowlist. Switching the restriction
//  off keeps the ticks, so switching it back on does not lose them.
//
//  A new list confines reading as well as sending. That is what somebody picking one chat for
//  an assistant means by it, and the narrower answer is the one to have to opt out of. A token
//  whose list confined only sending keeps doing that until its switch is changed.
//
//  See `docs/MCP.md`.

import BBAuth

package struct MCPChatAllowlistDraft: Equatable, Sendable {
  /// Whether the token is confined to the chats in `chats`.
  package var restrictsChats: Bool
  /// The chats ticked, by GUID.
  package var chats: Set<String>
  /// Whether the list confines what it may read as well as where it may send.
  package var limitsReading: Bool

  /// The list the token has now: ticked, and switched on, when it has one.
  package init(_ client: MCPClientRecord) {
    restrictsChats = client.allowedChats != nil
    chats = Set(client.allowedChats ?? [])
    limitsReading = client.allowedChats == nil || client.limitsReading
  }

  package init(restrictsChats: Bool, chats: Set<String>, limitsReading: Bool = true) {
    self.restrictsChats = restrictsChats
    self.chats = chats
    self.limitsReading = limitsReading
  }

  /// The allowlist the server is asked to store: nil for none, and a list (possibly empty,
  /// which allows no chat) when the restriction is on. Sorted, as the server stores it.
  package var allowedChats: [String]? {
    restrictsChats ? chats.sorted() : nil
  }

  /// Whether the server is asked to confine reading: never without a list.
  package var confinesReading: Bool { restrictsChats && limitsReading }

  /// What to say under the ticked list.
  package var selectionSummary: String {
    chats.isEmpty
      ? "Nothing is ticked, so this token could not \(limitsReading ? "use" : "send to") any chat."
      : "\(chats.count.counted("chat")) ticked."
  }
}
