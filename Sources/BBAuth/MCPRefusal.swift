//  MCPRefusal
//  Why the MCP endpoint just turned an assistant away, for the person setting one up.
//
//  An assistant that cannot connect shows its user a client-side error that rarely names
//  the cause, and the server's answer to it (a 404, a 401, a 403) is read by the client, not
//  by a person. So the stages that refuse a request also tell the registry WHY, and the app's
//  connect panel shows the newest reason beside "Waiting for the assistant to connect".
//
//  Held in memory and never written: it is a hint for the person at the screen, not a record
//  (the audit log is the record), and a scan through a tunnel must not turn into writes. It
//  carries no address and no token, only the reason, the token's row when the token was
//  recognized, and when it happened.
//
//  See `docs/MCP.md`.

import Foundation

/// One request the MCP endpoint refused, and why.
package struct MCPRefusal: Sendable, Equatable {

  /// Why, in the order the endpoint's stages run.
  package enum Reason: String, Sendable, Equatable, CaseIterable {
    /// The access controller has blocked this caller, on any route.
    case blocked
    /// Reachable From does not admit this caller: the 404 an unmounted path answers.
    case notReachable
    /// The request came from a web page (it carried `Origin`).
    case fromWebPage
    /// No access token was presented.
    case tokenMissing
    /// A token was presented that no row matches.
    case tokenUnknown
    /// The token was recognized and has expired.
    case tokenExpired
    /// The token was recognized and has been revoked.
    case tokenRevoked
    /// The stdio bridge asked while Allow Claude Desktop is off.
    case stdioBridgeOff
  }

  package let reason: Reason
  /// The token's row, when the token was recognized; nil before a token was read or when it
  /// matched nothing.
  package let clientID: Int64?
  package let at: Date

  package init(reason: Reason, clientID: Int64? = nil, at: Date) {
    self.reason = reason
    self.clientID = clientID
    self.at = at
  }
}
