//  GroupChatShortcutModelTests
//  The install, test-send and verify sequence, against a scripted Shortcuts CLI.
//
//  Nothing here runs the real `shortcuts`: the manager is built over a command that answers
//  from a list and records what it was asked to run, and an opener that records the file it
//  was handed. What is asserted is the sequence a person walks: an install that only opens a
//  sheet is not called a success, a test with no address to send to asks for one rather than
//  guessing, and every step reads Shortcuts again afterwards.

import BBCore
import BBShortcuts
import BlueBubblesAppCore
import Foundation
import Testing
import os

@Suite("Group chat Shortcut model")
@MainActor
struct GroupChatShortcutModelTests {

  /// A Shortcuts CLI that answers from a list.
  actor ScriptedShortcuts: ShortcutsCommanding {
    var installed: [String] = []
    private(set) var runs: [String] = []
    var runSucceeds = true

    func list() async throws -> [String] { installed }
    func run(name: String, inputPath: String?) async throws -> ShortcutRunResult {
      runs.append(name)
      return ShortcutRunResult(succeeded: runSucceeds, output: runSucceeds ? "" : "failed")
    }
    func sign(input: String, output: String) async throws {
      FileManager.default.createFile(atPath: output, contents: Data("signed".utf8))
    }
    func install() { installed = [GroupChatShortcut.name] }
    func failRuns() { runSucceeds = false }
  }

  private static func model(
    _ command: ScriptedShortcuts, ownAddress: String? = "someone@example.com",
    server: Bool = true
  ) -> GroupChatShortcutModel {
    let manager = GroupChatShortcutManager(command: command, opener: { _ in })
    return GroupChatShortcutModel(
      doors: .init(
        shortcuts: { server ? manager : nil },
        ownAddress: { ownAddress },
        privateAPIEnabled: {
          guard server else { throw ServerNotRunning() }
          return false
        }))
  }

  @Test("The section shows only once the Private API is known to be off")
  func shownWhenPrivateAPIIsOff() async {
    let running = Self.model(ScriptedShortcuts())
    #expect(!running.isShown)
    await running.readPrivateAPIState()
    #expect(running.isShown)

    let stopped = Self.model(ScriptedShortcuts(), server: false)
    await stopped.readPrivateAPIState()
    #expect(!stopped.isShown)
  }

  /// `install()` returns when the import sheet is showing, before the person has decided.
  @Test("An install that opened the sheet is waiting on the person, not a success")
  func installWaits() async {
    let command = ScriptedShortcuts()
    let model = Self.model(command)
    await model.refresh()
    #expect(model.hasChecked)
    #expect(!model.isInstalled)

    await model.install()
    #expect(model.runner.outcome.map { if case .waiting = $0 { true } else { false } } == true)
    #expect(!model.isInstalled)

    // The person chose Add Shortcut; Check Again reads Shortcuts again.
    await command.install()
    await model.refresh()
    #expect(model.isInstalled)
  }

  @Test("The test goes to this Mac's own address, and says where it went")
  func testSendsToTheOwnAddress() async {
    let command = ScriptedShortcuts()
    await command.install()
    let model = Self.model(command)
    await model.refresh()

    await model.sendTest()
    #expect(await command.runs == [GroupChatShortcut.name])
    #expect(model.runner.outcome?.text.contains("someone@example.com") == true)
    #expect(model.runner.outcome?.isFailure == false)
  }

  /// A test that silently messaged the wrong person is worse than one that asks.
  @Test("With no address of its own, the test asks for one and sends nothing")
  func testAsksForAnAddress() async {
    let command = ScriptedShortcuts()
    await command.install()
    let model = Self.model(command, ownAddress: nil)
    await model.refresh()

    await model.sendTest()
    #expect(model.needsAddress)
    #expect(model.runner.outcome?.isFailure == true)
    #expect(await command.runs.isEmpty)

    model.testAddress = "someone@example.com"
    await model.sendTest()
    #expect(await command.runs == [GroupChatShortcut.name])
    #expect(model.runner.outcome?.isFailure == false)
  }

  @Test("A run the CLI refuses names the permission prompt as the likely cause")
  func refusedRun() async {
    let command = ScriptedShortcuts()
    await command.install()
    await command.failRuns()
    let model = Self.model(command)
    await model.refresh()

    await model.sendTest()
    #expect(model.runner.outcome?.text.contains("Always Allow") == true)
  }

  @Test("With no server every action says so rather than doing nothing")
  func noServer() async {
    let model = Self.model(ScriptedShortcuts(), server: false)
    await model.install()
    #expect(model.runner.failure == ServerNotRunning().body)
    await model.remove()
    #expect(model.runner.failure == ServerNotRunning().body)
  }
}
