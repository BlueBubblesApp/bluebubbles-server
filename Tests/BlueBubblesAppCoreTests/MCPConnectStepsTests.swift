//  MCPConnectStepsTests
//  What the connect panel tells a person to do for each assistant, and which buttons it
//  offers beside each step.
//
//  The buttons are the part a person trusts without reading: Show in Finder appears only for
//  a folder that is there (the app never creates one in another vendor's space), and Claude
//  Desktop gets Restart only while it runs, Open only while it is installed and not running.

import BBAuth
import BBCore
import Foundation
import Testing

@testable import BlueBubblesAppCore

@Suite("The connect panel's steps")
struct MCPConnectStepsTests {

  private static let token = "bbmcp_0123456789abcdefghijklmnopqrstuvwxyzABCDEFG"
  private static let home = URL(filePath: "/Users/someone", directoryHint: .isDirectory)
  private static let program = "/Applications/BlueBubbles.app/Contents/Helpers/x"

  private static func host(
    existing: Set<String> = [], claudeDesktop: ClaudeDesktopState = .notRunning
  ) -> MCPConnectHost {
    MCPConnectHost(
      home: home,
      // A folder's URL ends in a slash; the set names it without one.
      exists: { url in
        var path = url.path(percentEncoded: false)
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return existing.contains(path)
      },
      claudeDesktop: claudeDesktop)
  }

  private static func steps(
    _ assistant: MCPAssistant, grants: Set<MCPGrant> = [.read],
    host: MCPConnectHost = host()
  ) -> [MCPConnectStep] {
    MCPConnectSteps.steps(
      for: assistant, port: 1234, token: token, grants: grants, host: host, program: program)
  }

  @Test("Steps are numbered from one, and the number is the identity")
  func numbering() {
    for assistant in MCPAssistant.allCases {
      let steps = Self.steps(assistant)
      #expect(steps.map(\.number) == Array(1...steps.count), "\(assistant.title)")
      #expect(Set(steps.map(\.id)).count == steps.count)
    }
  }

  @Test("Every assistant is handed the token, once, somewhere it can copy it")
  func everyAssistantGetsTheToken() {
    for assistant in MCPAssistant.allCases {
      let copied = Self.steps(assistant).compactMap(\.snippet?.text).joined(separator: "\n")
      #expect(copied.components(separatedBy: Self.token).count == 2, "\(assistant.title)")
    }
  }

  @Test("Claude Code is a command to run, with a button that opens Terminal")
  func claudeCode() throws {
    let steps = Self.steps(.claudeCode)
    #expect(steps.count == 3)
    let step = try #require(steps.first)
    #expect(step.instruction.contains("terminal"))
    #expect(step.snippet?.copyLabel == "Copy Command")
    #expect(step.snippet?.text.hasPrefix("claude mcp add --transport http") == true)
    #expect(step.controls == [.openTerminal])
  }

  @Test("Claude Code is started with events on, then given the server's own command")
  func claudeCodeEvents() {
    let steps = Self.steps(.claudeCode)
    #expect(steps[1].snippet?.text.contains("CLAUDE_CODE_EXPERIMENTAL_MCP_EVENTS=1") == true)
    #expect(steps[1].instruction.contains("beta"))
    #expect(steps[2].snippet?.text == "/bluebubbles:listen")
    #expect(steps[2].instruction.contains("/bluebubbles:catch_up"))
    // The command carries the name the first step gave the server.
    #expect(steps[0].snippet?.text.contains(" bluebubbles http") == true)
  }

  @Test("Only a token that may send is said to ask questions a thumbs up answers")
  func claudeCodeAnswers() {
    // The one setup makes may not send, so it has no question to put a thumbs up on.
    let first = Self.steps(.claudeCode, grants: MCPTokenDraft.firstToken.grants)
    #expect(!first.contains { $0.instruction.contains("thumbs up") })
    #expect(!Self.steps(.claudeCode, grants: [.read, .chats])[2].instruction.contains("thumbs up"))
    let sending = Self.steps(.claudeCode, grants: [.read, .send])[2].instruction
    #expect(sending.contains("thumbs up"))
    #expect(sending.contains("With Allow Sending on"), "the grant alone sends nothing")
  }

  @Test("Codex keeps the token in a variable, and the file names only the variable")
  func codex() {
    let steps = Self.steps(.codex)
    #expect(steps.count == 3)
    #expect(steps[0].instruction.contains("~/.zshrc"))
    #expect(steps[0].instruction.contains("holds none"))
    #expect(steps[0].snippet?.text == "export BLUEBUBBLES_MCP_TOKEN=\"\(Self.token)\"")
    #expect(steps[1].instruction.contains("~/.codex/config.toml"))
    #expect(steps[1].snippet?.text.contains(Self.token) == false)
    #expect(steps[1].snippet?.text.contains("bearer_token_env_var") == true)
    #expect(steps[2].controls == [.openTerminal])
    #expect(MCPConnectSteps.note(for: .codex).contains("~/.zshrc holds the token"))
  }

  @Test("Cursor's file is shown in Finder when it exists, its folder when only that does")
  func cursorFinder() {
    let folder = "/Users/someone/.cursor"
    let file = folder + "/mcp.json"
    #expect(Self.steps(.cursor)[0].controls.isEmpty, "a folder that is not there was offered")
    #expect(
      Self.steps(.cursor, host: Self.host(existing: [folder]))[0].controls
        == [.openFolder(URL(filePath: folder + "/"))])
    #expect(
      Self.steps(.cursor, host: Self.host(existing: [folder, file]))[0].controls
        == [.revealFile(URL(filePath: file))])
    #expect(Self.steps(.cursor)[0].instruction.contains("~/.cursor/mcp.json"))
  }

  @Test("VS Code's file is per workspace, so there is no folder to show")
  func vsCode() {
    let steps = Self.steps(.vsCode, host: Self.host(existing: ["/Users/someone/.vscode"]))
    #expect(steps.count == 1)
    #expect(steps[0].instruction.contains(".vscode/mcp.json"))
    #expect(steps[0].controls.isEmpty)
    #expect(MCPAssistant.vsCode.configurationFile(home: Self.home) == nil)
  }

  @Test("Claude Desktop: the switch, then the file, then a restart only while it runs")
  func claudeDesktop() throws {
    let folder = "/Users/someone/Library/Application Support/Claude"
    let running = Self.steps(
      .claudeDesktop, host: Self.host(existing: [folder], claudeDesktop: .running))
    #expect(running.count == 3)
    #expect(running[0].controls == [.allowClaudeDesktop])
    #expect(running[0].snippet == nil)
    #expect(running[1].instruction.contains("claude_desktop_config.json"))
    #expect(running[1].controls == [.openFolder(URL(filePath: folder + "/"))])
    let configuration = try #require(running[1].snippet?.text)
    #expect(configuration.contains("\"command\": \"\(Self.program)\""))
    #expect(running[2].controls == [.restartClaudeDesktop])

    let stopped = Self.steps(.claudeDesktop, host: Self.host(claudeDesktop: .notRunning))
    #expect(stopped[2].controls == [.openClaudeDesktop])
    #expect(!stopped[2].controls.contains(.restartClaudeDesktop))

    let missing = Self.steps(.claudeDesktop, host: Self.host(claudeDesktop: .notInstalled))
    #expect(missing[2].controls.isEmpty)
    #expect(missing[2].instruction.hasPrefix("Install Claude Desktop"))
  }

  @Test("Each button says what it does")
  func controlTitles() {
    let url = URL(filePath: "/tmp")
    #expect(MCPConnectStep.Control.openTerminal.title == "Open Terminal")
    #expect(MCPConnectStep.Control.revealFile(url).title == "Show in Finder")
    #expect(MCPConnectStep.Control.openFolder(url).title == "Show in Finder")
    #expect(MCPConnectStep.Control.restartClaudeDesktop.title == "Restart Claude Desktop")
    #expect(MCPConnectStep.Control.openClaudeDesktop.title == "Open Claude Desktop")
    #expect(MCPConnectStep.Control.allowClaudeDesktop.title == "Allow Claude Desktop")
  }

  @Test("Each configuration file is where its vendor documents it, under the real home")
  func configurationFiles() {
    #expect(
      MCPAssistant.codex.configurationFile(home: Self.home)?.path(percentEncoded: false)
        == "/Users/someone/.codex/config.toml")
    #expect(
      MCPAssistant.cursor.configurationFile(home: Self.home)?.path(percentEncoded: false)
        == "/Users/someone/.cursor/mcp.json")
    #expect(
      MCPAssistant.claudeDesktop.configurationFile(home: Self.home)?.path(percentEncoded: false)
        == "/Users/someone/Library/Application Support/Claude/claude_desktop_config.json")
    #expect(MCPAssistant.claudeCode.configurationFile(home: Self.home) == nil)
  }

  @Test("The note under the steps says where the token now is")
  func notes() {
    for assistant in MCPAssistant.allCases {
      #expect(MCPConnectSteps.note(for: assistant).contains("holds the token"))
    }
  }
}
