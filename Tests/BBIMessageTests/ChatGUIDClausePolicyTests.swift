//  ChatGUIDClausePolicyTests
//  A requested chat GUID is resolved by one rule, in one place, on reads and sends alike.
//
//  Rule 3 in the root AGENTS.md: chat GUIDs are not comparable, so a query never writes
//  `c.guid = ?`, and a prefix the client REQUESTED is honored wherever the database keeps
//  the services apart. `ChatGUID.matchPlan()` is the rule, and three things hold it:
//
//  - `MessageQueryPlan.chatCondition(_:alias:)` is the one SQL producer. It interpolates the
//    alias, so no source line spells a chat alias next to a GUID comparison; any line that
//    does is a second producer. The candidate clause was hand-built five times, and one copy
//    fell back to `c.guid = ?` for a GUID `ChatGUID` could not parse. The aliases are the two
//    this module joins `chat` as; `chat.guid = ?` in `MessageFilter` is the client's own
//    statement text being parsed, not SQL we run.
//  - Nothing outside `ChatGUID` expands a GUID with `ChatGUID.lookupCandidates()`, the
//    service-blind list. Expanding through it is how an `SMS;-;X` request came to read and
//    send to the iMessage conversation as well: every spelling, whatever was asked.
//  - Every helper send resolves its chat through the lookups that check the chat's service
//    (`requireChat(forSending:)`, `requireConversation(forSending:)`), because Messages can
//    hold an address's iMessage and SMS conversations as one chat.
//
//  The clause's behavior is asserted here too, beside the scans; the rows it selects on
//  both database shapes are `RequestedServiceReadTests`.

import BBCore
import BBTestSupport
import GRDB
import Testing

@testable import BBIMessage

@Suite("Chat GUID clauses have one producer")
struct ChatGUIDClausePolicyTests {

  static let home = #"AGENTS.md, "Chat GUIDs are not stable and not comparable""#

  static let oneClauseProducer = PolicyRule(
    rule: "A chat-GUID clause in SQL is built only by `MessageQueryPlan.chatCondition`, never "
      + "by hand against a chat alias's `guid`.",
    fix: "Call `MessageQueryPlan.chatCondition(_:alias:)` and interpolate the `SQL` it "
      + "returns, which carries its own arguments.",
    home: home)

  static let serviceAwareExpansion = PolicyRule(
    rule: "A requested chat GUID is resolved by `ChatGUID.matchPlan()`, which honors the "
      + "service it names; nothing outside `ChatGUID` expands it with the service-blind "
      + "`lookupCandidates()`.",
    fix: "Resolve it through `ChatGUID.matchPlan()`, or in SQL through "
      + "`MessageQueryPlan.chatCondition(_:alias:)`.",
    home: home)

  static let checkedHelperSends = PolicyRule(
    rule: "Every helper send resolves its chat through a lookup that checks the service the "
      + "GUID named, because Messages can hold an address's iMessage and SMS conversations "
      + "as one chat.",
    fix: "Use `IMChatRegistry.requireChat(forSending:)` or `requireConversation(forSending:)`.",
    home: home)

  @Test("No source compares a chat alias's guid except through chatCondition")
  func oneProducer() throws {
    let pattern = try SourceScanner.regex(#"\b(c|cF)\.guid\s*(=|IN\b)"#)
    let files = try SourceScanner.swiftFiles(under: "Sources", minimum: 101)
    // Every match spells `.guid`, tested first because a regex pass per code line is slow.
    let offenses = SourceScanner.offenses(in: files) { _, line in
      line.code.contains(".guid") && line.code.contains(pattern)
    }
    #expect(offenses.isEmpty, Self.oneClauseProducer.comment(offenses))
  }

  @Test("No source expands a requested GUID with the service-blind candidate list")
  func noServiceBlindExpansion() throws {
    let files = try SourceScanner.swiftFiles(under: "Sources", "Helper", minimum: 150)
    let offenses = SourceScanner.offenses(in: files) { file, line in
      file.path != "Sources/BBCore/ChatGUID.swift" && line.code.contains("lookupCandidates(")
    }
    #expect(offenses.isEmpty, Self.serviceAwareExpansion.comment(offenses))
  }

  @Test("Every helper send resolves its chat through a service-checked lookup")
  func helperSendsCheckTheService() throws {
    let files = try [
      "Helper/BlueBubblesHelper/IMCoreBridge+Sending.swift",
      "Helper/BlueBubblesHelper/IMCoreBridge+Polls.swift",
    ].map(SourceScanner.file)
    let unchecked = try SourceScanner.regex(
      #"requireChat\(guid:|requireConversation\((?!forSending:)"#)
    let checked = files.flatMap(\.codeLines).filter { $0.code.contains("forSending:") }
    // Non-vacuity: a rename that dropped every call would otherwise pass as clean.
    #expect(checked.count >= 10, "only \(checked.count) checked lookups; the scan is not reading")
    let offenses = SourceScanner.offenses(in: files) { _, line in line.code.contains(unchecked) }
    #expect(offenses.isEmpty, Self.checkedHelperSends.comment(offenses))
  }

  @Test("An unparsable GUID is still matched as a candidate list, never with =")
  func unparsableGUIDUsesTheList() throws {
    let clause = try Self.rendered(MessageQueryPlan.chatCondition("not a chat guid"))
    #expect(clause.sql == "c.guid IN (?)")
    #expect(clause.arguments == ["not a chat guid"])
    let aliased = try Self.rendered(MessageQueryPlan.chatCondition("x", alias: "cF"))
    #expect(aliased.sql.hasPrefix("cF.guid IN"))
  }

  @Test("An SMS request's clause names its own spelling and `any;`, and nothing else")
  func smsClauseIsStrict() throws {
    let clause = try Self.rendered(MessageQueryPlan.chatCondition("SMS;-;+12025550143"))
    #expect(clause.sql == "c.guid IN (?, ?)")
    #expect(clause.arguments == ["SMS;-;+12025550143", "any;-;+12025550143"])
  }

  /// The arguments in placeholder order, which is the order SQLite binds them in: the
  /// preferred spellings, the fallback, and the preferred again for the `NOT EXISTS` probe.
  @Test("An iMessage request's clause reaches SMS and RCS only when no iMessage row exists")
  func iMessageClauseFallsBack() throws {
    let clause = try Self.rendered(
      MessageQueryPlan.chatCondition("iMessage;-;+12025550143", alias: "cF"))
    #expect(clause.sql.contains("NOT EXISTS (SELECT 1 FROM chat cFPref"))
    #expect(
      clause.arguments == [
        "iMessage;-;+12025550143", "any;-;+12025550143",
        "SMS;-;+12025550143", "RCS;-;+12025550143",
        "iMessage;-;+12025550143", "any;-;+12025550143",
      ])
  }

  @Test("An `any;` request names every spelling")
  func anyClauseNamesEverySpelling() throws {
    let clause = try Self.rendered(MessageQueryPlan.chatCondition("any;-;+12025550143"))
    #expect(clause.sql == "c.guid IN (?, ?, ?, ?)")
  }

  /// The clause as SQLite is handed it: its text, and its arguments in placeholder order.
  ///
  /// Rendered on an empty in-memory database, because rendering takes a connection and the
  /// clause reads nothing from one. The arguments are read back by selecting each numbered
  /// parameter, `?1` to `?n`, with the clause's own bindings: what SQLite binds to each
  /// placeholder, in order, rather than the list as it was assembled.
  private static func rendered(_ clause: SQL) throws -> (sql: String, arguments: [String]) {
    try DatabaseQueue().read { db in
      let built = try clause.build(db)
      let count = built.sql.filter { $0 == "?" }.count
      let select = "SELECT " + (1...count).map { "?\($0)" }.joined(separator: ", ")
      let row = try #require(try Row.fetchOne(db, sql: select, arguments: built.arguments))
      return (built.sql, (0..<count).map { row[$0] as String? ?? "" })
    }
  }
}
