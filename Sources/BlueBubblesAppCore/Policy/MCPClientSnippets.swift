//  MCPClientSnippets
//  The configuration an assistant is given to reach this server's MCP endpoint.
//
//  Shown beside a token the one time the token is shown, on the service's page and in setup,
//  so the two cannot hand out different instructions. Every snippet but one is HTTP with a
//  bearer token. Claude Desktop's can only launch a program, so its snippet launches the
//  command-line tool shipped inside the app, `bluebubbles-server mcp stdio`, with the token in
//  its environment rather than its arguments, and the port given so the tool never opens the
//  server's database. That bridge answers only while Allow Claude Desktop is on, which the
//  connect panel's first step for it is (`MCPConnectSteps`).
//
//  Codex names an environment variable for its bearer token (`bearer_token_env_var` in
//  `~/.codex/config.toml`), so its configuration holds no token: the token goes in a line
//  that exports the variable, `environmentLine(token:)`, and the file names only the
//  variable. Where a client can keep the token out of its configuration file, it does.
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

import BBAuth
import Foundation

/// The assistants a ready-made configuration is written for.
///
/// The case is identity; `title` is what a person reads. What a person does with each is
/// `MCPConnectSteps`.
package enum MCPAssistant: String, CaseIterable, Identifiable, Sendable {
  case claudeCode, codex, cursor, vsCode, claudeDesktop

  package var id: String { rawValue }

  package var title: String {
    switch self {
    case .claudeCode: "Claude Code"
    case .codex: "Codex"
    case .cursor: "Cursor"
    case .vsCode: "VS Code"
    case .claudeDesktop: "Claude Desktop"
    }
  }

  /// The file the configuration goes in, as a person types it, or nil when there is no one
  /// file: a command (Claude Code) or a file per workspace (VS Code).
  package var configurationPath: String? {
    switch self {
    case .claudeCode, .vsCode: nil
    case .codex: "~/.codex/config.toml"
    case .cursor: "~/.cursor/mcp.json"
    case .claudeDesktop: "~/Library/Application Support/Claude/claude_desktop_config.json"
    }
  }

  /// `configurationPath` under `home`.
  package func configurationFile(home: URL) -> URL? {
    configurationPath.map { home.appending(path: String($0.dropFirst("~/".count))) }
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

  /// The command-line tool inside an app bundle, which Claude Desktop launches.
  package static func commandLineProgram(inApp bundle: URL) -> String {
    bundle.appending(
      path: "Contents/Helpers/bluebubbles-server.app/Contents/MacOS/bluebubbles-server"
    )
    .path(percentEncoded: false)
  }

  /// The configuration for one assistant, with the token filled in.
  ///
  /// - Parameter program: the command-line tool a launched bridge runs; the one inside the
  ///   running app unless given.
  package static func snippet(
    for assistant: MCPAssistant, port: Int, token: String,
    program: String = commandLineProgram(inApp: Bundle.main.bundleURL)
  ) -> String {
    let url = endpoint(port: port)
    switch assistant {
    case .claudeCode:
      return """
        claude mcp add --transport http \(serverName) \(url) \\
          --header "\(authorization(token: token))"
        """
    case .codex:
      // No token: Codex reads it from the variable `environmentLine(token:)` exports.
      return """
        [mcp_servers.\(serverName)]
        url = "\(url)"
        bearer_token_env_var = "\(MCPAccessToken.environmentVariable)"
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
    case .claudeDesktop:
      return """
        {
          "mcpServers": {
            "\(serverName)": {
              "command": "\(jsonEscaped(program))",
              "args": ["mcp", "stdio", "--port", "\(port)"],
              "env": { "\(MCPAccessToken.environmentVariable)": "\(token)" }
            }
          }
        }
        """
    }
  }

  /// The shell line that puts the token where an assistant reading it from the environment
  /// finds it, or nil for an assistant whose configuration carries the token itself.
  ///
  /// The same variable the stdio bridge reads, so one name means "the BlueBubbles token"
  /// wherever it is set.
  package static func environmentLine(for assistant: MCPAssistant, token: String) -> String? {
    switch assistant {
    case .codex: "export \(MCPAccessToken.environmentVariable)=\"\(token)\""
    case .claudeCode, .cursor, .vsCode, .claudeDesktop: nil
    }
  }

  /// A path as a JSON string's contents: an app moved into a folder whose name has a quote or
  /// a backslash would otherwise write a configuration that does not parse.
  private static func jsonEscaped(_ text: String) -> String {
    text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
  }
}
