//  SocketEventNameTests
//  The Socket.IO event names are a frozen wire, so the list is golden.
//
//  A client subscribes to an event by its name, and a shipped client cannot learn a new
//  spelling: `updated-message` is not `message-updated`, and `imessage-aliases-removed` is
//  plural while the webhook picker offers it singular, because both are what clients match
//  on. A rename compiles, every test of the payload passes, and the client simply stops
//  hearing the event. So every `EventName("…")` spelled under `Sources/` is read and compared
//  with the list below in both directions: a name that changed, appeared or vanished fails.
//
//  An addition is not forbidden, but it is a new contract the moment a client reads it, so it
//  is made here on purpose rather than by accident.

import BBTestCore
import Foundation
import Testing

@Suite("Socket.IO event names are frozen")
struct SocketEventNameTests {

  static let frozen = PolicyRule(
    rule: "The Socket.IO event names are a fixed contract: a shipped client matches on each "
      + "spelling and cannot learn a new one.",
    fix: "Restore the name. If the change is a deliberate addition, add it to `golden` here, "
      + "knowing it becomes a contract the moment a client reads it.",
    home: #"AGENTS.md, "Client compatibility outranks everything, including security fixes.""#)

  /// Every event name the server spells, as clients receive it.
  static let golden: Set<String> = [
    "new-message", "updated-message", "message-send-error",
    "group-name-change", "group-icon-changed", "group-icon-removed",
    "participant-removed", "participant-added", "participant-left",
    "chat-read-status-changed", "typing-indicator", "hello-world",
    "new-server", "server-update", "server-update-downloading", "server-update-installing",
    "incoming-facetime", "ft-call-status-changed", "new-findmy-location",
    "imessage-aliases-removed",
    // The webhook picker's singular spelling of the event above; a webhook subscribed
    // through the UI carries it, so matching accepts both.
    "imessage-alias-removed",
    "scheduled-message-error", "scheduled-message-sent", "scheduled-message-deleted",
    "scheduled-message-updated", "scheduled-message-created",
    "settings-backup-created", "settings-backup-deleted", "settings-backup-updated",
    "theme-backup-created", "theme-backup-deleted", "theme-backup-updated",
  ]

  @Test("The event names spelled in the source are exactly the golden list")
  func namesAreFrozen() throws {
    let declaration = try SourceScanner.regex(#"EventName\("([^"]+)"\)"#)
    var spelled: Set<String> = []
    for file in try SourceScanner.swiftFiles(under: "Sources", minimum: 101)
    where file.text.contains("EventName(\"") {
      for line in file.codeLines {
        for match in line.code.matches(of: declaration) {
          if let name = match.output[1].substring { spelled.insert(String(name)) }
        }
      }
    }
    #expect(Self.golden.count == 32, "the golden list is 32 names")
    let changed =
      spelled.subtracting(Self.golden).sorted().map { "added or renamed: \($0)" }
      + Self.golden.subtracting(spelled).sorted().map { "missing: \($0)" }
    #expect(changed.isEmpty, Self.frozen.comment(changed))
  }
}
