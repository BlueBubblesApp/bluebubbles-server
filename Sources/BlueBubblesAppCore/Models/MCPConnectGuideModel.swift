//  MCPConnectGuideModel
//  What the connect panel reads and does beside a token just created: the token's row, the
//  Allow Claude Desktop switch, whether Claude Desktop is running, and the buttons.
//
//  A page model rather than `@State`, so the sequence (read the row when the token table
//  moves, read and write the switch, follow Claude Desktop, run a button) is driven by a test
//  through doors. What the panel SAYS is decided in `MCPConnectSteps` and `MCPConnectStatus`.
//
//  **Nothing here is on a timer.** The row is re-read when `MCPClientsModel.version` moves,
//  the switch when its key's settings version does (the view keys a `.task(id:)` on each),
//  and Claude Desktop's state when an app launches or quits, which macOS announces.
//
//  The switch is the MCP service's own field, written through `SettingsModel` under the key
//  the service's form writes, so the form and this panel are one setting. The buttons only
//  open things; see `MCPConnectSteps` for why none of them writes into another app's folder.

import BBAuth
import BBBuiltIns
import BBCore
import Foundation
import Observation

@MainActor
@Observable
package final class MCPConnectGuideModel {

  /// What the panel needs from the server and from this Mac.
  package struct Doors {
    /// The token's row as stored now, or nil with no server.
    package var client: @MainActor (Int64) async throws -> MCPClientRecord?
    package var home: URL
    package var exists: (URL) -> Bool
    package var claudeDesktop: @MainActor () -> ClaudeDesktopState
    /// Runs until canceled, calling its argument whenever an app launches or quits.
    package var followApplications: @MainActor (@escaping @MainActor () -> Void) async -> Void
    /// Does what a button says. Never asked for the switch, which is a setting.
    package var perform: @MainActor (MCPConnectStep.Control) async throws -> Void

    package init(
      client: @escaping @MainActor (Int64) async throws -> MCPClientRecord?,
      home: URL,
      exists: @escaping (URL) -> Bool,
      claudeDesktop: @escaping @MainActor () -> ClaudeDesktopState,
      followApplications: @escaping @MainActor (@escaping @MainActor () -> Void) async -> Void,
      perform: @escaping @MainActor (MCPConnectStep.Control) async throws -> Void
    ) {
      self.client = client
      self.home = home
      self.exists = exists
      self.claudeDesktop = claudeDesktop
      self.followApplications = followApplications
      self.perform = perform
    }
  }

  /// The key the service's form writes Allow Claude Desktop under.
  package static let stdioBridgeKey = BuiltInManifests.mcp.storageKey(
    for: \MCPFields.allowStdioBridge)

  /// The minted token's row as last read; nil before the first read.
  package private(set) var client: MCPClientRecord?
  /// Whether Allow Claude Desktop is on, or nil before the first read.
  package private(set) var isStdioBridgeAllowed: Bool?
  package private(set) var claudeDesktop: ClaudeDesktopState
  /// Why the row or the switch could not be read.
  package private(set) var readProblem: String?

  /// A button or the switch in flight, and why it failed. Runs its body as the operator.
  package let runner = ActionRunner()

  @ObservationIgnored private let settings: SettingsModel
  @ObservationIgnored private let doors: Doors

  package init(settings: SettingsModel, doors: Doors) {
    self.settings = settings
    self.doors = doors
    self.claudeDesktop = doors.claudeDesktop()
  }

  /// This Mac as the steps need it.
  package var host: MCPConnectHost {
    MCPConnectHost(home: doors.home, exists: doors.exists, claudeDesktop: claudeDesktop)
  }

  package var status: MCPConnectStatus { MCPConnectStatus(client: client) }

  // MARK: - Reading

  /// Reads the token's row, for its last use.
  package func readClient(id: Int64) async {
    do {
      client = try await doors.client(id)
      readProblem = nil
    } catch {
      readProblem = DiagnosticText.sentence(for: error)
    }
  }

  /// Reads Allow Claude Desktop. Unset is off, the field's default.
  package func readStdioBridge() async {
    do {
      let stored = try await settings.string(forKey: Self.stdioBridgeKey) ?? ""
      isStdioBridgeAllowed = MCPFields().allowStdioBridge.decode(stored)
      readProblem = nil
    } catch {
      readProblem = DiagnosticText.sentence(for: error)
    }
  }

  /// Follows Claude Desktop launching and quitting until the caller's task is canceled.
  package func followClaudeDesktop() async {
    claudeDesktop = doors.claudeDesktop()
    await doors.followApplications { [weak self] in
      guard let self else { return }
      claudeDesktop = doors.claudeDesktop()
    }
  }

  // MARK: - Doing

  /// Writes Allow Claude Desktop, as the service's form does.
  package func setStdioBridge(_ allowed: Bool) async {
    await runner.perform {
      try await settings.set(
        allowed ? "true" : "false", forKey: Self.stdioBridgeKey, isSecret: false)
      isStdioBridgeAllowed = allowed
      return nil
    }
  }

  /// Runs a step's button.
  package func perform(_ control: MCPConnectStep.Control) async {
    if control == .allowClaudeDesktop {
      await setStdioBridge(!(isStdioBridgeAllowed ?? false))
      return
    }
    await runner.perform {
      try await doors.perform(control)
      claudeDesktop = doors.claudeDesktop()
      return nil
    }
  }
}
