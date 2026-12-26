//  MCPConnectGuideModelTests
//  What the connect panel reads and does: the token's row for its status, the Allow Claude
//  Desktop switch, Claude Desktop launching and quitting, and the buttons.
//
//  Through doors, so no app on this Mac is opened, quit or looked for: a button press is
//  recorded, never performed.

import BBAuth
import BBCore
import BBTestCore
import BBTestSupport
import Foundation
import Testing

@testable import BlueBubblesAppCore

@Suite("The connect panel's model")
@MainActor
struct MCPConnectGuideModelTests {

  /// Everything the doors were asked, and what they answer.
  @MainActor
  private final class FakeMac {
    var row: MCPClientRecord?
    var rowError: (any Error)?
    var claudeDesktop = ClaudeDesktopState.notRunning
    var performed: [MCPConnectStep.Control] = []
    var performError: (any Error)?
    /// Called by the test to announce a launch or a quit, once the follow is listening.
    var announce: (@MainActor () -> Void)?

    func doors() -> MCPConnectGuideModel.Doors {
      MCPConnectGuideModel.Doors(
        client: { [self] _ in
          if let rowError { throw rowError }
          return row
        },
        home: URL(filePath: "/Users/someone", directoryHint: .isDirectory),
        exists: { _ in false },
        claudeDesktop: { [self] in claudeDesktop },
        followApplications: { [self] changed in
          announce = changed
          // Until the caller's task is canceled, as the live follow does.
          let (stream, continuation) = AsyncStream<Void>.makeStream()
          for await _ in stream {}
          // Used after the loop, so the stream stays open until the task is canceled.
          continuation.finish()
        },
        perform: { [self] control in
          if let performError { throw performError }
          performed.append(control)
        })
    }
  }

  private static func record(lastUsedAt: Date? = nil) -> MCPClientRecord {
    MCPClientRecord(
      id: 7, name: "Codex", tokenHint: "abcdefgh", grants: [.read], allowedChats: nil,
      createdAt: Date(timeIntervalSince1970: 1_800_000_000), expiresAt: nil,
      lastUsedAt: lastUsedAt)
  }

  @Test("The status follows the token's row: waiting, then connected once it is used")
  func statusFollowsTheRow() async throws {
    let mac = FakeMac()
    let guide = MCPConnectGuideModel(settings: SettingsModel(), doors: mac.doors())
    #expect(guide.status == .waiting)

    mac.row = Self.record()
    await guide.readClient(id: 7)
    #expect(guide.status == .waiting)

    mac.row = Self.record(lastUsedAt: Date(timeIntervalSince1970: 1_800_000_060))
    await guide.readClient(id: 7)
    #expect(guide.status == .connected)
    #expect(guide.readProblem == nil)
  }

  @Test("A row that cannot be read says so")
  func rowReadFails() async {
    let mac = FakeMac()
    mac.rowError = ServerNotRunning()
    let guide = MCPConnectGuideModel(settings: SettingsModel(), doors: mac.doors())
    await guide.readClient(id: 7)
    #expect(guide.readProblem == ServerNotRunning().body)
    #expect(guide.status == .waiting)
  }

  @Test("The switch reads the service's field, unset as off, and writes it as the form does")
  func stdioBridgeSwitch() async throws {
    let settings = SettingsModel()
    await settings.attach(try await TestSettings.store())
    let guide = MCPConnectGuideModel(settings: settings, doors: FakeMac().doors())
    #expect(guide.isStdioBridgeAllowed == nil, "read before it was asked")

    await guide.readStdioBridge()
    #expect(guide.isStdioBridgeAllowed == false)

    await guide.setStdioBridge(true)
    #expect(guide.isStdioBridgeAllowed == true)
    #expect(guide.runner.failure == nil)
    #expect(
      try await settings.string(forKey: MCPConnectGuideModel.stdioBridgeKey) == "true")
    #expect(MCPConnectGuideModel.stdioBridgeKey.hasSuffix("allow_stdio_bridge"))

    // A write from anywhere else is what the next read sees.
    try await settings.set("false", forKey: MCPConnectGuideModel.stdioBridgeKey, isSecret: false)
    await guide.readStdioBridge()
    #expect(guide.isStdioBridgeAllowed == false)

    // The switch's control, pressed, flips it.
    await guide.perform(.allowClaudeDesktop)
    #expect(guide.isStdioBridgeAllowed == true)
  }

  @Test("With no server the switch says why it could not be read or written")
  func stdioBridgeWithNoServer() async {
    let guide = MCPConnectGuideModel(settings: SettingsModel(), doors: FakeMac().doors())
    await guide.readStdioBridge()
    #expect(guide.readProblem == ServerNotRunning().body)
    await guide.setStdioBridge(true)
    #expect(guide.runner.failure == ServerNotRunning().body)
    #expect(guide.isStdioBridgeAllowed == nil)
  }

  @Test("A button is handed to this Mac, and Claude Desktop's state is read again after it")
  func buttons() async {
    let mac = FakeMac()
    let guide = MCPConnectGuideModel(settings: SettingsModel(), doors: mac.doors())
    await guide.perform(.openTerminal)
    mac.claudeDesktop = .running
    await guide.perform(.openClaudeDesktop)
    #expect(mac.performed == [.openTerminal, .openClaudeDesktop])
    #expect(guide.claudeDesktop == .running)
    #expect(guide.host.claudeDesktop == .running)
    #expect(guide.runner.failure == nil)

    mac.performError = AppDidNotQuit(name: "Claude Desktop")
    await guide.perform(.restartClaudeDesktop)
    #expect(guide.runner.failure?.contains("Quit it yourself") == true)
  }

  @Test("Claude Desktop launching and quitting is followed until the panel goes away")
  func followsClaudeDesktop() async throws {
    let mac = FakeMac()
    let guide = MCPConnectGuideModel(settings: SettingsModel(), doors: mac.doors())
    let follow = Task { await guide.followClaudeDesktop() }
    let announce = try await waitFor("the follow to start listening") { mac.announce }

    mac.claudeDesktop = .running
    announce()
    #expect(guide.claudeDesktop == .running)
    mac.claudeDesktop = .notInstalled
    announce()
    #expect(guide.claudeDesktop == .notInstalled)

    follow.cancel()
    await follow.value
  }

  @Test("An app that is missing or will not quit says so in a sentence")
  func appErrors() {
    #expect(DiagnosticText.sentence(for: AppNotInstalled(name: "Terminal")).contains("Terminal"))
    #expect(
      DiagnosticText.sentence(for: AppDidNotQuit(name: "Claude Desktop"))
        .contains("was not restarted"))
    #expect(MCPConnectApps.claudeDesktopBundleID == "com.anthropic.claudefordesktop")
  }
}
