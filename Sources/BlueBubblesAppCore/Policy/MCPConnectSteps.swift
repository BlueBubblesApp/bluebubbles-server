//  MCPConnectSteps
//  What a person does to connect one assistant to the token just created, a step at a time,
//  with a button beside each step that can do the work.
//
//  Decided here and drawn by `MCPConnectGuide`, so what each assistant is told, and which
//  buttons it gets, is asserted in a test rather than read off a view.
//
//  The buttons only open things and show things: Terminal, a folder in Finder, Claude
//  Desktop. **Nothing here writes into another app's folder.** A folder that does not exist
//  gets no Show in Finder button rather than one that creates it, because a folder the app
//  made would be the app guessing at another vendor's layout. Restart Claude Desktop is
//  offered only while it is running, Open Claude Desktop only while it is installed and not
//  running, and neither when it is not installed.
//
//  A step that carries a configuration carries the token in it (Codex's export line carries
//  it instead of the file), so this file is held to `MCPTokenSecrecyPolicyTests` like the
//  snippets it shows.
//
//  See `docs/MCP.md`.

import BBCore
import BBInterfaces
import Foundation

/// Where Claude Desktop is, as the steps need to know it.
package enum ClaudeDesktopState: Equatable, Sendable {
  case notInstalled
  case notRunning
  case running
}

/// What the steps need to know about this Mac: where home is, what is there, and whether
/// Claude Desktop is running. Read by the caller, so the steps are a function of it.
package struct MCPConnectHost {
  package let home: URL
  /// Whether something exists at a path. Asked of the configuration folders only.
  package let exists: (URL) -> Bool
  package let claudeDesktop: ClaudeDesktopState

  package init(home: URL, exists: @escaping (URL) -> Bool, claudeDesktop: ClaudeDesktopState) {
    self.home = home
    self.exists = exists
    self.claudeDesktop = claudeDesktop
  }
}

/// One numbered step of connecting an assistant.
package struct MCPConnectStep: Identifiable, Equatable {

  /// A button, or the switch, drawn beside a step.
  package enum Control: Hashable, Identifiable {
    /// The service's Allow Claude Desktop switch, written as the service's form writes it.
    case allowClaudeDesktop
    case openTerminal
    /// Finder, with this file selected.
    case revealFile(URL)
    /// Finder, showing this folder. A folder whose name starts with a dot is hidden, so it
    /// is opened rather than selected in its parent.
    case openFolder(URL)
    case openClaudeDesktop
    case restartClaudeDesktop

    package var id: Self { self }

    /// What the button says. The switch's label is the field's own.
    package var title: String {
      switch self {
      case .allowClaudeDesktop: "Allow Claude Desktop"
      case .openTerminal: "Open Terminal"
      case .revealFile, .openFolder: "Show in Finder"
      case .openClaudeDesktop: "Open Claude Desktop"
      case .restartClaudeDesktop: "Restart Claude Desktop"
      }
    }
  }

  /// Text to copy, and what its Copy button is called.
  package struct Snippet: Equatable {
    package let text: String
    package let copyLabel: String
  }

  /// From 1, and the step's identity.
  package let number: Int
  package let instruction: String
  package let snippet: Snippet?
  package let controls: [Control]

  package var id: Int { number }
}

package enum MCPConnectSteps {

  private typealias Part = (String, MCPConnectStep.Snippet?, [MCPConnectStep.Control])

  /// What `assistant` needs done to connect to `port` with `token`, in order.
  ///
  /// - Parameter grants: what the token may do, so a step never offers what it may not.
  package static func steps(
    for assistant: MCPAssistant, port: Int, token: String, grants: Set<MCPGrant>,
    host: MCPConnectHost,
    program: String = MCPClientSnippets.commandLineProgram(inApp: Bundle.main.bundleURL)
  ) -> [MCPConnectStep] {
    let configuration = MCPConnectStep.Snippet(
      text: MCPClientSnippets.snippet(for: assistant, port: port, token: token, program: program),
      copyLabel: "Copy Configuration")
    let finder = folderControls(for: assistant, host: host)
    let parts: [Part] =
      switch assistant {
      case .claudeCode:
        claudeCodeParts(command: configuration.text, canSend: grants.contains(.send))
      case .codex:
        [
          (
            "Add this line to ~/.zshrc. Codex reads the token from this variable, so its "
              + "configuration file holds none:",
            MCPClientSnippets.environmentLine(for: .codex, token: token)
              .map { .init(text: $0, copyLabel: "Copy Line") }, []
          ),
          ("Add this to ~/.codex/config.toml:", configuration, finder),
          (
            "Open a new terminal window, so the line above is read, and start Codex from it.",
            nil, [.openTerminal]
          ),
        ]
      case .cursor:
        [
          (
            "Add this to ~/.cursor/mcp.json, merging it into the mcpServers the file may "
              + "already have:", configuration, finder
          )
        ]
      case .vsCode:
        [("Add this to .vscode/mcp.json in your workspace:", configuration, [])]
      case .claudeDesktop:
        [
          (
            "Turn on Allow Claude Desktop. Claude Desktop starts this app's command-line "
              + "tool to connect, and the server answers it only while this is on.",
            nil, [.allowClaudeDesktop]
          ),
          (
            "Add this to ~/Library/Application Support/Claude/claude_desktop_config.json, "
              + "merging it into the mcpServers the file may already have:",
            configuration, finder
          ),
          claudeDesktopLastStep(host.claudeDesktop),
        ]
      }
    return parts.enumerated().map { index, part in
      MCPConnectStep(
        number: index + 1, instruction: part.0, snippet: part.1, controls: part.2)
    }
  }

  private static func claudeCodeParts(command: String, canSend: Bool) -> [Part] {
    [
      (
        "Run this in a terminal:", .init(text: command, copyLabel: "Copy Command"),
        [.openTerminal]
      ),
      (
        "To have it act on your texts as they arrive, start it with events on. This is a beta "
          + "in Claude Code: it needs a paid Claude plan, and it listens only while this "
          + "session is open.",
        .init(text: claudeCodeWithEvents, copyLabel: "Copy Command"), []
      ),
      (
        "Then type this in Claude Code. If you were away, \(slashCommand(.catchUp)) goes "
          + "through what you texted in the meantime."
          + (canSend
            ? " With Allow Sending on it can text you back, and a thumbs up on a question it "
              + "sends you means yes." : ""),
        .init(text: slashCommand(.listen), copyLabel: "Copy Command"), []
      ),
    ]
  }

  /// Claude Code with MCP events on. Code mode is off because Claude Code has not
  /// delivered events with it on. A setting the installed version does not know is ignored.
  private static let claudeCodeWithEvents =
    "CLAUDE_CODE_EXPERIMENTAL_MCP_EVENTS=1 CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=0 claude"

  private static func slashCommand(_ command: AssistantCommand) -> String {
    command.slashCommand(serverName: MCPClientSnippets.serverName)
  }

  /// Said under the steps: where the token now is, so it is not shared by accident.
  package static func note(for assistant: MCPAssistant) -> String {
    switch assistant {
    case .codex:
      "This address works for an assistant on this Mac. The line in ~/.zshrc holds the token, "
        + "so keep it out of anything you share or commit."
    case .claudeDesktop:
      "Claude Desktop reaches the server on this Mac. The configuration holds the token, so "
        + "keep it out of anything you share or commit."
    case .claudeCode, .cursor, .vsCode:
      "This address works for an assistant on this Mac. The configuration holds the token, "
        + "so keep it out of anything you share or commit."
    }
  }

  /// Show in Finder for the assistant's configuration, only where there is something to
  /// show: the file selected when it exists, its folder when only that does, nothing else.
  static func folderControls(for assistant: MCPAssistant, host: MCPConnectHost)
    -> [MCPConnectStep.Control]
  {
    guard let file = assistant.configurationFile(home: host.home) else { return [] }
    if host.exists(file) { return [.revealFile(file)] }
    let folder = file.deletingLastPathComponent()
    return host.exists(folder) ? [.openFolder(folder)] : []
  }

  /// Claude Desktop reads its configuration when it starts.
  private static func claudeDesktopLastStep(_ state: ClaudeDesktopState)
    -> (String, MCPConnectStep.Snippet?, [MCPConnectStep.Control])
  {
    let readsOnStart = "It reads the configuration when it starts."
    return switch state {
    case .running:
      ("Restart Claude Desktop, so it reads the configuration again.", nil, [.restartClaudeDesktop])
    case .notRunning: ("Open Claude Desktop. \(readsOnStart)", nil, [.openClaudeDesktop])
    case .notInstalled: ("Install Claude Desktop, then open it. \(readsOnStart)", nil, [])
    }
  }
}
