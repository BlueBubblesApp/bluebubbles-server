//  GroupChatShortcutModel
//  The install, test-send and verify sequence behind the group chat Shortcut section.
//
//  Three steps a person has to take in order, each answered by reading Shortcuts again:
//  install (Shortcuts shows a sheet only a person can confirm), test (the first run raises
//  the permission prompt, and Always Allow is what creates the grant), verify (`shortcuts
//  list` is the only detection there is). The sequence sat on `GroupChatShortcutSection` as
//  five `private func`s, which no test could reach; here `GroupChatShortcutModelTests` drives
//  it against a scripted Shortcuts CLI. Why the screen exists, and why removal is a person's
//  job, is the section's header.
//
//  Its doors are handed over rather than reached for, so a test supplies them: the
//  Shortcut manager the server holds (nil with no server), the Mac's own iMessage address,
//  and the Private API switch that decides whether the section shows at all.

import BBCore
import BBShortcuts
import Observation

@MainActor
@Observable
package final class GroupChatShortcutModel {

  package struct Doors {
    /// The server's Shortcut manager; nil while there is no server.
    package let shortcuts: @MainActor () -> GroupChatShortcutManager?
    /// This Mac's own iMessage address, where the test is sent when nobody names one.
    package let ownAddress: @MainActor () async -> String?
    /// Whether the Private API is on for Messages. Throws with no server.
    package let privateAPIEnabled: @MainActor () async throws -> Bool

    package init(
      shortcuts: @escaping @MainActor () -> GroupChatShortcutManager?,
      ownAddress: @escaping @MainActor () async -> String?,
      privateAPIEnabled: @escaping @MainActor () async throws -> Bool
    ) {
      self.shortcuts = shortcuts
      self.ownAddress = ownAddress
      self.privateAPIEnabled = privateAPIEnabled
    }
  }

  private let doors: Doors

  /// Every action's busy flag and outcome, attributed to the operator.
  package let runner = ActionRunner()

  package private(set) var isInstalled = false
  /// False until the first read has answered, so the tag says "Checking…" rather than a
  /// "Not installed" nobody has established.
  package private(set) var hasChecked = false
  /// Filled only when the Mac's own iMessage address could not be determined, so the test
  /// send has somewhere to go. Empty is the normal, invisible case.
  package var testAddress = ""
  /// Whether to ask for `testAddress`. Asking every user when an address is already known
  /// would be a question with an obvious answer.
  package private(set) var needsAddress = false
  /// Nil until the switch has been read, and with no server: the section draws nothing
  /// until it is known, so it does not flash in and out on a server with the Private API on.
  package private(set) var privateAPIEnabled: Bool?

  package init(doors: Doors) {
    self.doors = doors
  }

  /// Whether the section is shown: only while the Private API is known to be off. With it
  /// on, the helper creates groups directly, and an install button would be a second answer
  /// to a question that already has one.
  package var isShown: Bool { privateAPIEnabled == false }

  // MARK: - Reading

  package func readPrivateAPIState() async {
    do {
      privateAPIEnabled = try await doors.privateAPIEnabled()
    } catch {
      // `ServerNotRunning`, the only thing this read throws, and "not known" is how this
      // section says it: hidden.
      privateAPIEnabled = nil
    }
  }

  /// Re-reads whether the shortcut is present. Forced rather than cached: the person may
  /// have deleted it in the Shortcuts app since the last look, and this is exactly where
  /// they would come to find out.
  package func refresh() async {
    guard let shortcuts = doors.shortcuts() else { return }
    isInstalled = await shortcuts.status(forceRefresh: true).isInstalled
    hasChecked = true
    if !isInstalled { needsAddress = false }
  }

  // MARK: - Actions

  /// Hands the signed Shortcut to the Shortcuts app.
  package func install() async {
    guard let shortcuts = doors.shortcuts() else {
      runner.report(.failed(ServerNotRunning().body))
      return
    }
    let unprepared: @MainActor (any Error) -> ActionOutcome? = {
      .failed("The Shortcut could not be prepared. \(DiagnosticText.sentence(for: $0))")
    }
    await runner.perform(failure: unprepared) {
      try await shortcuts.install()
      // Deliberately NOT reported as success. `install()` returns when the import sheet is
      // showing, and the person has not decided yet; "installed" here would be a lie
      // roughly half the time.
      return .waiting(
        "Shortcuts is asking you to confirm. Choose Add Shortcut, then use Send Test "
          + "Message below.")
    }
    await refresh()
  }

  /// Sends one real message, which is what creates the permission grant.
  package func sendTest() async {
    guard let shortcuts = doors.shortcuts() else {
      runner.report(.failed(ServerNotRunning().body))
      return
    }
    // The CLI reports every failure as the same sentence, so the outcome explains the likely
    // cause instead of quoting it. A first run is overwhelmingly the answer.
    let unanswered: @MainActor (any Error) -> ActionOutcome? = { _ in
      .failed(
        "The test did not complete. If macOS asked for permission, choose Always Allow "
          + "and try again; a one-time Allow does not persist.")
    }
    await runner.perform(failure: unanswered) {
      // The Mac's own iMessage address, so the common case needs no input. Falling back to
      // asking rather than to a guess: a test that silently messaged the wrong person is
      // worse than one that takes a moment to set up.
      var recipient = testAddress.trimmingCharacters(in: .whitespacesAndNewlines)
      if recipient.isEmpty {
        recipient = await doors.ownAddress() ?? ""
      }
      guard !recipient.isEmpty else {
        needsAddress = true
        return .failed(
          "This Mac's own iMessage address could not be determined. Enter an address to "
            + "send the test to.")
      }
      try await shortcuts.send(
        recipients: [recipient],
        message: "BlueBubbles test message: group chat Shortcut is set up correctly.")
      return .done("Test message sent to \(recipient). Group chat creation is ready.")
    }
    await refresh()
  }

  /// Opens the Shortcuts app for the person to delete the Shortcut there. The CLI has no
  /// `delete`, and installing a second copy would stop both from running.
  package func remove() async {
    guard let shortcuts = doors.shortcuts() else {
      runner.report(.failed(ServerNotRunning().body))
      return
    }
    let unopened: @MainActor (any Error) -> ActionOutcome? = {
      .failed("The Shortcuts app could not be opened. \(DiagnosticText.sentence(for: $0))")
    }
    await runner.perform(failure: unopened) {
      try await shortcuts.revealForRemoval()
      return .waiting(
        "Shortcuts is open. Delete “\(GroupChatShortcut.name)” there, then choose Check "
          + "Again. macOS provides no way for an app to remove a shortcut for you, and "
          + "installing a second copy would stop both from running.")
    }
  }
}
