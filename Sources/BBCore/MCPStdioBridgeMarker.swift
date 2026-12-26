//  MCPStdioBridgeMarker
//  The header `bluebubbles-server mcp stdio` puts on every request, and what the MCP route
//  says when the operator has not allowed it.
//
//  Here because two modules that may not import each other both need it: the protocol layer
//  (`MCPStdioBridge`) sets it, and the HTTP layer's MCP stage (`MCPAccessStage`) reads it.
//  The stage refuses a marked request BEFORE the token is read, so a refused bridge never
//  counts as a token's use: the app's connect panel reads a token's first use as "the
//  assistant connected", and a refusal recorded as a use would read as "Connected" beside a
//  Claude Desktop that cannot connect.
//
//  The mark is not a credential and the switch is not a boundary: a client holding a valid
//  token can reach the endpoint without the bridge. See `docs/MCP.md`.

package enum MCPStdioBridgeMarker {

  /// Lowercased, as the route reads headers.
  package static let header = "x-bluebubbles-mcp-bridge"
  package static let value = "stdio"

  /// The refusal's sentence, which the bridge hands its client as the answer.
  package static let refusal =
    "Claude Desktop connections are switched off on this server. Turn on Allow Claude "
    + "Desktop on the Agent & MCP page."
}
