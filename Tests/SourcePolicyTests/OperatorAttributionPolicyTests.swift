//  OperatorAttributionPolicyTests
//  Every change the app makes to the server is recorded as the person's.
//
//  The audit log records work nothing attributed as `unattributed`, deliberately: blaming the
//  person at the Mac for work nobody traced is the worse error. So the app has to say when
//  the person is acting, and it does so with `asOperator` around the call. A screen that
//  forgets does not fail; it writes an audit row that says nobody did it. This scan is what
//  makes forgetting fail the build.
//
//  It finds each call that changes audited state (a settings write, an access-control change,
//  a webhook or schedule change, an import, a license exchange) and walks back through the
//  braces that enclose it. One of those scopes has to be opened by `asOperator`, by an
//  explicit `AuditContext` scope (the app's own bookkeeping is `.system`), or by one of the
//  LANES below, each of which is itself checked to run its body as the operator. A call
//  through one of the DOORS below needs none at the call site: the door opens one inside
//  every write it offers, and that is checked too.

import BBTestCore
import Foundation
import Testing

@Suite("Operator attribution policy")
struct OperatorAttributionPolicyTests {

  static let asOperator = PolicyRule(
    rule: "Every change the app makes to audited server state runs inside `asOperator`, or the "
      + "audit log records it as nobody's.",
    fix: "Wrap the call in `asOperator { … }`, or make it through `model.settings`, whose every "
      + "write opens one.",
    home: "Sources/BlueBubblesApp/AGENTS.md, "
      + #""A change the app makes to the server runs inside `asOperator`""#)

  /// Calls that change state the audit log records, by the names the app's code gives the
  /// objects it calls them on. Receiver names rather than method names alone, because
  /// `set(` and `write(` are everywhere: a JSON builder, `UserDefaults`, a settings batch.
  static let auditedCalls = [
    #"\b(store|settings)\.(set|trySet|write|remove)\("#,
    // `SettingsModel` held by a model or an editor rather than reached through `model.`.
    #"\bsettingsModel\.(set|write|reset)\("#,
    #"\bsetting\.write\("#,
    #"resetToDefaults\("#,
    #"(accessControl|\$0)\.(unblock|allow|disallow|clearAllBlocks|blockPermanently)\("#,
    #"\b(create|update|delete)Webhook\("#,
    #"\bscheduling\.(create|update|delete|clearFinished)\("#,
    #"\bimporter\.apply\("#,
    #"\bsubscription\.(refresh|remove)\("#,
    // An MCP access token minted, changed or revoked.
    #"\bregistry\.(create|update|setGrants|setAllowedChats|revoke)\("#,
  ]

  /// What may open the enclosing scope.
  static let openers = ["asOperator", "AuditContext.acting(", "AuditContext.with("]

  /// Helpers that take a closure and run it as the operator, so a call inside one is
  /// attributed. Each names the file that defines it; `lanesRunAsOperator` reads that
  /// definition and fails if it stops doing so.
  static let lanes: [(opener: String, definedIn: String, definition: String)] = [
    ("screen.perform", "BlueBubblesAppCore/Models/ScreenModel.swift", "func perform("),
    // An `ActionRunner` is named `runner`, or ends in `Runner`, so its lane can be found.
    ("runner.perform", "BlueBubblesAppCore/Models/ActionRunner.swift", "func perform("),
    ("Runner.perform", "BlueBubblesAppCore/Models/ActionRunner.swift", "func perform("),
  ]

  /// Objects whose every write runs as the operator, so a call through one is attributed
  /// wherever it is made. `owner` and `member` name the receiver as the app spells it
  /// (`model.settings.set(`); `doorsRunAsOperator` reads each writer in `definedIn` and fails
  /// if one stops opening `asOperator`. `SettingsModel` is the one door to settings, and a
  /// view that had to remember `asOperator` around each of its writes is what it replaced.
  static let doors: [(owner: String, member: String, definedIn: String, writers: [String])] = [
    (
      "model.", "settings", "BlueBubblesAppCore/Models/SettingsModel.swift",
      [
        "func set<Value", "func write(_ setting:", "func set(_ value: String",
        "func write(_ batch:", "func reset(",
      ]
    ),
    // The same door held directly: a page model or a `FieldEditor` is handed the
    // `SettingsModel` itself, always under this name, and its writers are the ones above.
    (
      "", "settingsModel", "BlueBubblesAppCore/Models/SettingsModel.swift",
      ["func set<Value", "func write(_ setting:", "func set(_ value: String", "func reset("]
    ),
    // The facades' write methods open one themselves; see `ServerAccess.swift`.
    (
      "model.", "subscription", "BlueBubblesApp/ServerAccess.swift",
      ["func refresh(", "func remove("]
    ),
    ("model.", "messaging", "BlueBubblesApp/ServerAccess.swift", ["func schedule("]),
    (
      "model.", "accessControl", "BlueBubblesAppCore/Models/AccessControlModel.swift",
      [
        "func unblock(address:", "func unblock(id:", "func unblockAndAllow(",
        "func clearAllBlocks(", "func allow(", "func disallow(", "func trustLocalNetwork(",
      ]
    ),
    // The same child held directly by a view handed it in place of the app model
    // (`SecurityAdministration`), awaited under its own name. Spelled with the `await` so the
    // raw service behind the facade (`model.security.accessControl`) is still refused.
    (
      "await ", "accessControl", "BlueBubblesAppCore/Models/AccessControlModel.swift",
      [
        "func unblock(address:", "func unblock(id:", "func unblockAndAllow(",
        "func clearAllBlocks(", "func allow(", "func disallow(", "func trustLocalNetwork(",
      ]
    ),
    (
      "model.", "webhooks", "BlueBubblesAppCore/Models/WebhooksModel.swift",
      ["func register(", "func update(", "func remove("]
    ),
    (
      "model.", "mcpClients", "BlueBubblesAppCore/Models/MCPClientsModel.swift",
      ["func create(", "func update(", "func revoke("]
    ),
  ]

  /// Where every path below is written relative to: each names its target, because the
  /// app's models and decisions build in `BlueBubblesAppCore` beside the views.
  private static let app = "Sources/"

  @Test("Every audited change the app makes runs as the operator")
  func auditedChangesRunAsOperator() throws {
    // SIMPLE word boundaries. The default is Unicode's (UAX #29), under which a `.` between
    // letters does not break a word, so `\b` never matches inside `model.serverAdmin.x(`
    // and every call reached through a property would be silently skipped.
    let patterns = try Self.auditedCalls.map { try SourceScanner.regex($0) }
    let accepted = Self.openers + Self.lanes.map(\.opener)

    var offenses: [Offense] = []
    var auditedCallsFound = 0
    // FLOORS on what was scanned, so a walk that finds nothing cannot look like compliance.
    for file in try SourceScanner.files(under: ViewPlumbingPolicyTests.app, minimum: 11) {
      let sourceLines = file.lines
      let lines = sourceLines.map(\.code)
      for (index, line) in lines.enumerated() {
        for pattern in patterns {
          for match in line.matches(of: pattern) {
            auditedCallsFound += 1
            let receiver = line[..<match.range.lowerBound]
            // Through a door either way it can be spelled: the match naming the door
            // (`model.settings.set(`) or the match a call ON it (`model.webhooks.createWebhook(`).
            let throughDoor = Self.doors.contains { door in
              (receiver.hasSuffix(door.owner) && line[match.range].hasPrefix(door.member + "."))
                || receiver.hasSuffix(door.owner + door.member + ".")
            }
            if throughDoor { continue }
            guard !Self.isEnclosed(lines, line: index, before: match.range.lowerBound, by: accepted)
            else { continue }
            offenses.append(Offense(file, sourceLines[index]))
          }
        }
      }
    }

    #expect(
      auditedCallsFound > 15,
      "found only \(auditedCallsFound) audited calls; the patterns no longer match the app")
    #expect(offenses.isEmpty, Self.asOperator.comment(offenses))
  }

  @Test("Each lane the scan accepts runs its body as the operator")
  func lanesRunAsOperator() throws {
    for lane in Self.lanes {
      let source = try SourceScanner.file(Self.app + lane.definedIn).code
      let start = try #require(
        source.range(of: lane.definition), "\(lane.definedIn) no longer defines \(lane.opener)")
      // The definition's body: from its opening brace to the brace that closes it.
      let body = Self.braced(source, from: start.upperBound)
      #expect(
        body.contains("asOperator"),
        "\(lane.opener) in \(lane.definedIn) no longer runs its body as the operator")
    }
  }

  @Test("Each door the scan accepts runs every write it offers as the operator")
  func doorsRunAsOperator() throws {
    for door in Self.doors {
      let source = try SourceScanner.file(Self.app + door.definedIn).code
      for writer in door.writers {
        let start = try #require(
          source.range(of: writer), "\(door.definedIn) no longer defines `\(writer)`")
        let body = Self.braced(source, from: start.upperBound)
        // `asOperator` itself, or a lane that is checked above to open one.
        let attributes = ["asOperator"] + Self.lanes.map(\.opener)
        #expect(
          attributes.contains(where: body.contains),
          Comment(
            rawValue: "`\(writer)` in \(door.definedIn) no longer runs its write as the "
              + "operator, so every call through `\(door.owner)\(door.member)` is recorded "
              + "as unattributed"))
      }
    }
  }

  // MARK: - Reading source

  /// Whether the call at `column` on `line` sits inside a scope opened on a line containing
  /// one of `openers`, walking outwards brace by brace.
  private static func isEnclosed(
    _ lines: [String], line: Int, before column: String.Index, by openers: [String]
  ) -> Bool {
    var unclosed = 0
    var index = line
    var text = Substring(lines[line][..<column])
    while true {
      var position = text.endIndex
      while position > text.startIndex {
        position = text.index(before: position)
        switch text[position] {
        case "}":
          unclosed += 1
        case "{" where unclosed > 0:
          unclosed -= 1
        case "{":
          // This brace opens a scope around the call. Is it one that names the operator?
          let opener = text[..<position]
          if openers.contains(where: opener.contains) { return true }
        default:
          continue
        }
      }
      index -= 1
      guard index >= 0 else { return false }
      text = Substring(lines[index])
    }
  }

  /// The text between the first `{` at or after `start` and its matching `}`.
  private static func braced(_ source: String, from start: String.Index) -> Substring {
    guard let open = source[start...].firstIndex(of: "{") else { return "" }
    var depth = 0
    var position = open
    while position < source.endIndex {
      switch source[position] {
      case "{": depth += 1
      case "}":
        depth -= 1
        if depth == 0 { return source[open...position] }
      default: break
      }
      position = source.index(after: position)
    }
    return source[open...]
  }
}
