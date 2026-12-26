//  MCPConnectStatus
//  Whether the assistant being set up has connected yet, and, while it has not, the newest
//  reason the endpoint gave for turning a request away.
//
//  Connected means the token's row has a last use: the server writes a token's first use as
//  soon as it happens, and `MCPClientsModel` follows the table, so the panel moves the moment
//  the row does, with no timer on this side.
//
//  A refusal is a hint, not a verdict. The endpoint reports every refusal (`MCPRefusal`), most
//  of them nothing to do with the token on screen, so `MCPRefusalHint.relevant` keeps only
//  one that came after the token was minted AND concerns it: the token's own row, or no row
//  at all for the stages that refuse before a token is identified. A refusal that names a
//  different token is somebody else's assistant. Once the token has been used it is hidden:
//  the question it answers, "why has it not connected", no longer stands.
//
//  Each sentence says what to do, because the assistant's own error rarely names the cause.
//
//  See `docs/MCP.md`.

import BBAuth
import Foundation

/// Waiting for the assistant, or connected.
package enum MCPConnectStatus: Equatable, Sendable {
  case waiting
  case connected

  /// Connected once the token's row records a use. Nil (not read yet, or not found) waits.
  package init(client: MCPClientRecord?) {
    self = client?.lastUsedAt == nil ? .waiting : .connected
  }

  package func sentence(for assistant: MCPAssistant) -> String {
    switch self {
    case .waiting: "Waiting for \(assistant.title) to connect…"
    case .connected: "Connected. The token has been used, so the assistant can reach the server."
    }
  }

  package var tone: StatusTone {
    switch self {
    case .waiting: .informational
    case .connected: .good
    }
  }
}

/// Why the endpoint turned the assistant away, said as what to do about it.
package enum MCPRefusalHint {

  /// What a refusal is drawn in.
  package static let tone = StatusTone.attention
  package static let title = "The last attempt was refused"

  /// The newest refusal worth showing beside the token, or nil.
  ///
  /// - Parameters:
  ///   - refusal: The newest refusal the endpoint reported, from `MCPClientsModel`.
  ///   - clientID: The minted token's row.
  ///   - mintedAt: When the token was minted, by the server's clock, which stamps refusals.
  ///   - status: Whether the token has been used. A connected token shows no refusal.
  ///   - isStdioBridgeAllowed: Whether Allow Claude Desktop is on now. A bridge refusal from
  ///     before it was switched on is answered, so it is not shown.
  package static func relevant(
    _ refusal: MCPRefusal?, clientID: Int64, mintedAt: Date, status: MCPConnectStatus,
    isStdioBridgeAllowed: Bool
  ) -> MCPRefusal? {
    guard status == .waiting, let refusal, refusal.at >= mintedAt else { return nil }
    if refusal.reason == .stdioBridgeOff, isStdioBridgeAllowed { return nil }
    if let refused = refusal.clientID { return refused == clientID ? refusal : nil }
    return precedesToken(refusal.reason) ? refusal : nil
  }

  /// Whether the stage that refuses for `reason` runs before a token is identified, so a
  /// refusal for it names no row and may be this assistant's. The stdio bridge's switch is
  /// checked before the token, so a refused bridge is never counted as the token's use.
  package static func precedesToken(_ reason: MCPRefusal.Reason) -> Bool {
    switch reason {
    case .blocked, .notReachable, .fromWebPage, .stdioBridgeOff, .tokenMissing, .tokenUnknown:
      true
    case .tokenExpired, .tokenRevoked: false
    }
  }

  /// What happened and what to do, for the assistant being set up.
  package static func sentence(for reason: MCPRefusal.Reason, assistant: MCPAssistant) -> String {
    switch reason {
    case .blocked:
      "The server has blocked the address the request came from, after repeated failed "
        + "attempts. Unblock it under Settings \u{203A} Security, then try again."
    case .notReachable:
      "The request came from somewhere Reachable From does not admit. Change Reachable From "
        + "on the Agent & MCP page, or connect from this Mac."
    case .fromWebPage:
      "The request came from a web page. MCP clients are not web pages: connect from the "
        + "assistant itself, with the configuration above."
    case .tokenMissing where assistant == .codex:
      "The request carried no token. Codex reads it from "
        + "\(MCPAccessToken.environmentVariable): add the line above to ~/.zshrc, then start "
        + "Codex from a new terminal window."
    case .tokenMissing:
      "The request carried no token. Copy the configuration again: it holds the token."
    case .tokenUnknown:
      "The request carried a token this server does not know. The assistant has a different "
        + "token: copy the configuration again."
    case .tokenExpired:
      "This token has expired. Create a new token."
    case .tokenRevoked:
      "This token has been revoked. Create a new token."
    case .stdioBridgeOff where assistant == .claudeDesktop:
      "Claude Desktop asked while Allow Claude Desktop is off. Turn on the switch above, "
        + "then restart Claude Desktop: it stops asking after a refusal."
    case .stdioBridgeOff:
      "A request came through the Claude Desktop bridge while Allow Claude Desktop is off. "
        + "Turn it on on the Agent & MCP page."
    }
  }
}
