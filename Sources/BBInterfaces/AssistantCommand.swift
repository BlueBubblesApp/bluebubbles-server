//  AssistantCommand
//  The commands the MCP server offers an assistant's app.
//
//  Here because two modules have to agree and neither may import the other: `BBMCP` serves
//  the commands as MCP prompts, and the app's connect steps tell a person what to type. A
//  literal on each side would let the app name a command the server does not have.

/// An MCP prompt this server offers. The raw value is its name on the wire.
package enum AssistantCommand: String, Sendable, CaseIterable {
  /// Act on the person's texts as they arrive.
  case listen
  /// Act on the texts that arrived while nothing was listening.
  case catchUp = "catch_up"

  /// What a person types in Claude Code, for a server it knows as `serverName`.
  package func slashCommand(serverName: String) -> String { "/\(serverName):\(rawValue)" }
}
