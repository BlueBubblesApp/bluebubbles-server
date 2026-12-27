//  MCPInputs
//  What the MCP route reads: one JSON-RPC message, which this server's route layer passes on
//  whole and does not take apart.
//
//  No fields are declared, deliberately. The message's members (`method`, `params`, `id`)
//  are the Model Context Protocol's, read by the protocol layer above the router, and
//  declaring them here would put a second description of someone else's protocol in a
//  document that would then have to follow its revisions.

/// `POST /api/v2/mcp`.
package enum MCPEndpointInput {
  package static let input = RouteInput(
    Self.self,
    body: .raw(
      RawBodyDocumentation(
        "One JSON-RPC 2.0 message, as the Model Context Protocol's Streamable HTTP transport "
          + "sends it: a request, or a notification. Not the fields of this API; see the "
          + "protocol's specification for the methods and their parameters. A batch (a JSON "
          + "array) is not accepted.",
        contentType: "application/json")),
    [])
}

/// `GET` and `DELETE /api/v2/mcp`.
package enum MCPMethodNotAllowedInput {
  package static let input = RouteInput(
    Self.self,
    body: .none(
      "The endpoint takes `POST` only: it opens no event stream and keeps no session, so "
        + "there is nothing for `GET` to open or `DELETE` to end."),
    [])
}
