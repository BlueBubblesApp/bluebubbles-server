//  MCPClientSnippets
//  The configuration an assistant is given to reach this server's MCP endpoint.
//
//  Shown beside a token the one time the token is shown, on the service's page and in setup,
//  so the two cannot hand out different instructions. Every snippet is HTTP with a bearer
//  header, because that is the only transport the server speaks: there is no snippet that
//  launches a program, and none for a client that can only launch one.
//
//  The address is this Mac's own loopback address, written as `127.0.0.1` rather than a
//  name: under "This Mac only" the endpoint answers a request only when its `Host` names
//  loopback, and a snippet that resolved somewhere else would be refused with a 404 that
//  says nothing about why.
//
//  **A snippet carries the token, so it is a secret.** It is shown and copied, and never
//  logged: nothing here takes a logger, and `MCPTokenFlowTests` holds the flow to that.
//
//  See `docs/MCP.md`.

import Foundation

/// The assistants a ready-made configuration is written for.
///
/// The case is identity; `title` is what a person reads.
package enum MCPAssistant: String, CaseIterable, Identifiable, Sendable {
  case claudeCode, cursor, vsCode

  package var id: String { rawValue }

  package var title: String {
    switch self {
    case .claudeCode: "Claude Code"
    case .cursor: "Cursor"
    case .vsCode: "VS Code"
    }
  }

  /// Where the snippet goes, said above it.
  package var instruction: String {
    switch self {
    case .claudeCode: "Run this in a terminal:"
    case .cursor: "Add this to ~/.cursor/mcp.json:"
    case .vsCode: "Add this to .vscode/mcp.json in your workspace:"
    }
  }
}

package enum MCPClientSnippets {

  /// The route the endpoint is mounted on.
  package static let path = "/api/v2/mcp"

  /// The name the server is registered under in a client's configuration.
  package static let serverName = "bluebubbles"

  /// The endpoint as a client on this Mac reaches it.
  package static func endpoint(port: Int) -> String {
    "http://127.0.0.1:\(port)\(path)"
  }

  /// The header a client sends, as `name: value`.
  package static func authorization(token: String) -> String {
    "Authorization: Bearer \(token)"
  }

  /// The configuration for one assistant, with the token filled in.
  package static func snippet(for assistant: MCPAssistant, port: Int, token: String) -> String {
    let url = endpoint(port: port)
    switch assistant {
    case .claudeCode:
      return """
        claude mcp add --transport http \(serverName) \(url) \\
          --header "\(authorization(token: token))"
        """
    case .cursor:
      return """
        {
          "mcpServers": {
            "\(serverName)": {
              "url": "\(url)",
              "headers": { "Authorization": "Bearer \(token)" }
            }
          }
        }
        """
    case .vsCode:
      return """
        {
          "servers": {
            "\(serverName)": {
              "type": "http",
              "url": "\(url)",
              "headers": { "Authorization": "Bearer \(token)" }
            }
          }
        }
        """
    }
  }
}
