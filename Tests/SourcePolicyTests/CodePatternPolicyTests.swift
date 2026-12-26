//  CodePatternPolicyTests
//  The counted code patterns, as one table read in one pass.
//
//  Each rule here is a shape the tree still holds a known number of and may only hold fewer
//  of (a ceiling): an unexplained `try?`, a bare `Task {`, `@unchecked Sendable`. They were
//  stated in `AGENTS.md`, the module guides and the performance notes and held by nothing. A
//  shape no line may take at all (a ban) is not here: it is a SwiftLint rule in
//  `.swiftlint.yml`, which fails `swift build` and shows in the editor. SwiftLint cannot say
//  "at most N", so a ceiling stays a test.
//
//  One table rather than one suite per rule, because the cost that matters is test time.
//  Every row reads the same corpus (`Sources/` and `Helper/`, through the scanner's cache),
//  and the scan makes ONE pass over it for every row: a file is skipped for a row unless the
//  row's needle appears somewhere in its text, a plain byte search, and only a line holding
//  the needle is handed to the row's regular expression. Most rows never lex a file at all.
//
//  A ceiling fails only when the count rises above it. A site removed passes, so removing one
//  never turns the build red; lower the ceiling to the count when you are here anyway, or the
//  slack can be spent again on the same row.
//
//  Every allowlist entry carries the reason it is allowed, and an entry that no longer
//  matches anything fails the build, so the list cannot outlive what it names. Every failure
//  names the door to use instead.

import BBTestCore
import Foundation
import Testing

@Suite("Counted code patterns")
struct CodePatternPolicyTests {

  // MARK: - The table

  static let home = #"docs/TESTING.md, "Counted patterns""#

  /// Every row, in the order the table in `docs/TESTING.md` lists them.
  static let rows: [PatternRow] = ceilings

  static let ceilings: [PatternRow] = [
    PatternRow(
      name: "unexplained try?",
      needles: ["try?"],
      unless: ["Task.sleep", "clock.sleep"],
      context: .uncommented(above: 3),
      limit: .ceiling(141),
      rule: PolicyRule(
        rule: "A `try?` says where the failure goes, in a comment on its line or the three "
          + "above it; the unexplained ones may only become fewer.",
        fix: "Propagate the error, or say in a comment where the failure is reported or why "
          + "the value is only a glance. When the count falls, lower the ceiling.",
        home: #"AGENTS.md, "A `try?` says where the failure goes.""#)),
    PatternRow(
      name: "unowned task outside the app",
      needles: ["Task"],
      pattern: #"(^|[^\w.])Task\s*(\(\s*priority[^)]*\))?\s*\{"#,
      allowed: ["Sources/BlueBubblesApp/": "a view's button and a model's hop to the main actor"],
      limit: .ceiling(40),
      rule: PolicyRule(
        rule: "Work that outlives its caller belongs to an owner that can cancel it; the bare "
          + "`Task {` outside the app may only become fewer.",
        fix: "Use an `OwnedTask`, `SingleFlightTask` or `DrainLane`, or await the work. When the "
          + "count falls, lower the ceiling.",
        home: #"docs/agents/performance.md, "Timeouts, waits, retries and long-running "#
          + #"tasks each have one door""#)),
    PatternRow(
      name: "unchecked Sendable",
      needles: ["@unchecked"],
      pattern: #"@unchecked\s+Sendable"#,
      limit: .ceiling(8),
      rule: PolicyRule(
        rule: "`@unchecked Sendable` turns the compiler's check off; the count may only fall.",
        fix: "Hold the mutable state in `Locked` (an `OSAllocatedUnfairLock` in the helper) "
          + "and drop the annotation. When the count falls, lower the ceiling.",
        home: #"docs/agents/performance.md, "Locks""#)),
    PatternRow(
      name: "dispatch queue",
      needles: ["DispatchQueue"],
      limit: .ceiling(13),
      rule: PolicyRule(
        rule: "A `DispatchQueue` is a second concurrency model beside the cooperative pool; "
          + "the count may only fall.",
        fix: "Use an actor, `onOwnThread` for blocking work, or `Locked` for shared state. When "
          + "the count falls, lower the ceiling.",
        home: #"docs/agents/performance.md, "Async boundaries that have already bitten""#)),
    PatternRow(
      name: "shared singleton",
      needles: ["shared"],
      pattern: #"static\s+(let|var)\s+shared\b"#,
      limit: .ceiling(5),
      rule: PolicyRule(
        rule: "A `static let shared` is a dependency nothing injects; the count may only fall.",
        fix: "Build the value in the composition root and hand it to what uses it. When the "
          + "count falls, lower the ceiling.",
        home: #"docs/agents/architecture.md, "The composition root""#)),
    PatternRow(
      name: "lock outside Locked",
      needles: ["OSAllocatedUnfairLock"],
      scope: ["Sources/"],
      allowed: ["Sources/BBCore/Locked.swift": "the one wrapper"],
      limit: .ceiling(18),
      rule: PolicyRule(
        rule: "Shared state on the server is a `Locked`, whose state is reachable only inside "
          + "`withLock`; a direct `OSAllocatedUnfairLock` may only become rarer.",
        fix: "Use `Locked<State>`. When the count falls, lower the ceiling.",
        home: #"docs/agents/performance.md, "Locks""#)),
    PatternRow(
      name: "sleep outside the doors",
      needles: ["Task.sleep(", "clock.sleep("],
      pattern: #"\b(Task|clock)\.sleep\("#,
      allowed: [
        "Sources/BBCore/": "the doors themselves: `withTimeout`, `poll`, `OwnedTask` and the rest",
        "Helper/HelperShared/ResumeOnce.swift": "the helper's deadline, which cannot link BBCore",
      ],
      limit: .ceiling(30),
      rule: PolicyRule(
        rule: "A wait goes through a BBCore door (`withTimeout`, `poll`, `retrying`, a "
          + "`DrainLane` debounce); a bare sleep outside them may only become rarer.",
        fix: "Use the door for the shape: a deadline, a retry schedule or a debounce. When the "
          + "count falls, lower the ceiling.",
        home: #"AGENTS.md, "Never hand-roll a timeout, a wait, a retry loop or a "#
          + #"long-running task.""#)),
    PatternRow(
      name: "hand-rolled loop",
      needles: ["Task.isCancelled"],
      pattern: #"while\s+!Task\.isCancelled"#,
      allowed: ["Sources/BBCore/OwnedTask.swift": "the door's own loop"],
      limit: .ceiling(11),
      rule: PolicyRule(
        rule: "A loop that runs until canceled is `poll` or `retrying` with a `RetrySchedule`; "
          + "the hand-written `while !Task.isCancelled` loops may only become fewer.",
        fix: "Use `poll` or `retrying` (`BBCore/Polling.swift`). When the count falls, lower "
          + "the ceiling.",
        home: #"AGENTS.md, "Never hand-roll a timeout, a wait, a retry loop or a "#
          + #"long-running task.""#)),
    PatternRow(
      name: "task group racing a sleep",
      needles: ["TaskGroup"],
      pattern: #"with(Throwing)?(Discarding)?TaskGroup"#,
      context: .followedWithin(lines: 25, needles: [".sleep("]),
      allowed: ["Sources/BBCore/Timeout.swift": "`withTimeout`, the door"],
      limit: .ceiling(1),
      rule: PolicyRule(
        rule: "A deadline is `withTimeout`; a task group racing a sleep may only become rarer.",
        fix: "Use `withTimeout(_:operation:)`. When the count falls, lower the ceiling.",
        home: #"AGENTS.md, "Never hand-roll a timeout, a wait, a retry loop or a "#
          + #"long-running task.""#)),
    PatternRow(
      name: "raw continuation",
      needles: ["Continuation"],
      pattern: #"with(Checked|Unsafe)(Throwing)?Continuation"#,
      allowed: [
        "Sources/BBCore/": "`awaitContinuation`, `OnceContinuation` and the primitives under them",
        "Helper/HelperShared/ResumeOnce.swift": "the helper's latch, which cannot link BBCore",
      ],
      limit: .ceiling(4),
      rule: PolicyRule(
        rule: "A wait with a deadline, or one whose resumer may fire twice or never, is "
          + "`awaitContinuation`; a raw continuation is only for a callback that resumes "
          + "exactly once, and those may only become fewer.",
        fix: "Use `awaitContinuation(timeout:timeoutError:register:abandon:)`. When the count "
          + "falls, lower the ceiling.",
        home: #"AGENTS.md, "Never hand-roll a timeout, a wait, a retry loop or a "#
          + #"long-running task.""#)),
    PatternRow(
      name: "display string as identity",
      needles: ["case "],
      pattern: #"^\s*case\s+\w+\s*=\s*"([A-Z][^"]*|[^"]* [^"]*)""#,
      reads: .code,
      allowed: [
        "Sources/BBHTTPAPI/RouteModel.swift": "HTTP methods, which are the wire",
        "Sources/BBHTTPAPI/ResponseEnvelope.swift":
          "the v1 envelope's `message` and `error.type`, which clients branch on",
        "Sources/BBParity/Corpus.swift": "HTTP methods in a recorded fixture",
        "Sources/BBCore/ChatGUID.swift": "the services Messages names, as it names them",
        "Helper/BBPrivateAPIContract/WireKey.swift": "keys IMCore writes, spelled as it does",
        "Sources/BBSystem/FindMy.swift": "the FindMy cache's file names on disk",
      ],
      limit: .ceiling(22),
      rule: PolicyRule(
        rule: "A case is identity and its title is a computed property; the enums whose raw "
          + "value is the words a person reads may only become fewer.",
        fix: "Give the enum a `title` property and let the raw value go (or make it the wire "
          + "value it is, and allowlist the file with the contract). When the count falls, "
          + "lower the ceiling.",
        home: #"Sources/BlueBubblesApp/AGENTS.md, "A case is identity; its title is a "#
          + #"computed property""#)),
    PatternRow(
      name: "chat GUID equality",
      needles: ["guid", "GUID", "Guid"],
      pattern:
        #"(?i)(chat\w*\.guid|chatguid|choice\.guid|\$0\.guid)\s*[!=]=\s*(?!\s|nil\b)|[!=]=\s*(?!\s|nil\b)[\w$.]*chat\w*guid\b"#,
      limit: .ceiling(3),
      rule: PolicyRule(
        rule: "Chat GUIDs are never compared with `==`; the comparisons left may only become "
          + "fewer.",
        fix: "Use `ChatGUID.sameChat(_:_:)`. When the count falls, lower the ceiling.",
        home: #"AGENTS.md, "Chat GUIDs are not stable and not comparable.""#)),
    PatternRow(
      name: "debug-only code",
      needles: ["DEBUG"],
      pattern: #"#if\s+DEBUG\b"#,
      // 6, not 5: `DebugLaunchFlags.isHonored` is the one addition, and it is DEBUG on
      // purpose. A setting cannot gate it, because a setting is what an attacker would
      // write to point Messages at a helper, the updater at a feed or the license client at
      // an issuer of their own; the release side is pinned by `InjectedHelperChoiceTests`
      // and `FixedEndpointTests`.
      limit: .ceiling(6),
      rule: PolicyRule(
        rule: "A `#if DEBUG` is behavior a release build never runs and CI never tests; the "
          + "count may only fall.",
        fix: "Gate the behavior on a setting or a route requirement instead. When the count "
          + "falls, lower the ceiling.",
        home: home)),
    PatternRow(
      name: "swallowed IMCore failure",
      needles: ["try? IMCoreRuntime"],
      scope: ["Helper/"],
      limit: .ceiling(25),
      rule: PolicyRule(
        rule: "A `try?` on an `IMCoreRuntime` call folds \"this macOS lacks the selector\" into "
          + "the same nil as \"the property is nil\"; the ones left are effects and refusals "
          + "reported elsewhere, and may only become fewer.",
        fix: "Read through `IMCoreRuntime.readObject` / `readString` / `readBool` and the rest, "
          + "which record a missing selector; pass `absence: .expected` or "
          + "`.expectedBefore(macOS:)` where absence is the answer. When the count falls, "
          + "lower the ceiling.",
        home: #"docs/agents/private-api.md, "Optional reads record what is missing""#)),
  ]

  // MARK: - The pass

  /// What the one pass found, by row name: the lines that count, and the allowlisted lines.
  private static let findings: Result<[String: Findings], ScanFailure> = scan()

  @Test("Each row holds", arguments: rows.map(\.name))
  func rowHolds(_ name: String) throws {
    let row = try #require(Self.rows.first { $0.name == name })
    let found = try Self.findings.get()[name] ?? Findings()
    switch row.limit {
    case .ceiling(let ceiling):
      #expect(found.counted.count <= ceiling, row.rule.comment(found.counted))
    }
    for (entry, reason) in row.allowed.sorted(by: { $0.key < $1.key })
    where !found.allowedHits.contains(entry) {
      Issue.record(
        "\(row.name): \(entry) is allowed (\(reason)) but no longer matches; remove it")
    }
  }

  @Test("Every row is well formed")
  func rowsAreWellFormed() {
    #expect(Set(Self.rows.map(\.name)).count == Self.rows.count, "a row name is used twice")
    for row in Self.rows {
      #expect(!row.needles.isEmpty, "\(row.name) has no needle, so it would read every line")
      #expect(!row.needles.contains(""), "\(row.name) has an empty needle")
      #expect(!row.scope.isEmpty, "\(row.name) reads nothing")
      for (entry, reason) in row.allowed {
        #expect(!reason.isEmpty, "\(row.name): \(entry) is allowed with no reason")
      }
    }
  }

  private static func scan() -> Result<[String: Findings], ScanFailure> {
    do {
      // A floor, so a moved directory cannot pass as a clean tree.
      let files = try SourceScanner.files(under: ["Sources", "Helper"], minimum: 800)
      var expressions: [String: Regex<AnyRegexOutput>] = [:]
      for row in rows {
        if let pattern = row.pattern { expressions[row.name] = try SourceScanner.regex(pattern) }
      }
      var findings: [String: Findings] = [:]
      for file in files {
        let candidates = rows.filter { row in
          row.applies(to: file.path) && row.needles.contains { file.text.containsBytes($0) }
        }
        guard !candidates.isEmpty else { continue }
        let lines = file.lines
        for row in candidates {
          let allowance = row.allowance(for: file.path)
          for index in lines.indices {
            guard row.matches(lines, at: index, expression: expressions[row.name]) else {
              continue
            }
            if let allowance {
              findings[row.name, default: Findings()].allowedHits.insert(allowance)
            } else {
              findings[row.name, default: Findings()].counted.append(Offense(file, lines[index]))
            }
          }
        }
      }
      return .success(findings)
    } catch {
      return .failure(ScanFailure(description: "\(error)"))
    }
  }
}

// MARK: - Rows

/// One rule: what a line holds, where, and how many are left.
struct PatternRow: Sendable {
  enum Limit: Sendable {
    /// Exactly this many lines match outside the allowlist; the number only comes down. A
    /// ban (none may match) is a SwiftLint rule instead, in `.swiftlint.yml`.
    case ceiling(Int)
  }

  /// Which rendering of a line a row reads.
  enum Reads: Sendable {
    /// Comments removed and string contents removed: for what code does.
    case unquoted
    /// Comments removed and strings kept: for a rule about a literal.
    case code
  }

  /// What else a matching line needs, read from the lines around it.
  enum Context: Sendable {
    case none
    /// No comment on the line itself or on the `above` lines before it.
    case uncommented(above: Int)
    /// One of `needles` appears in the code of the matching line or the `lines` after it.
    case followedWithin(lines: Int, needles: [String])
  }

  let name: String
  /// A line is a candidate only if it holds one of these, found by a byte search before any
  /// regular expression runs. A file holding none of them is never lexed for this row.
  let needles: [String]
  /// A regular expression the candidate line must also match, or nil when a needle is the
  /// whole rule.
  var pattern: String? = nil
  var reads: Reads = .unquoted
  /// A line holding any of these is not a match.
  var unless: [String] = []
  var context: Context = .none
  /// Path prefixes, relative to the repository root.
  var scope: [String] = ["Sources/", "Helper/"]
  /// Path prefixes that may match, each with the reason. They are left out of the count.
  var allowed: [String: String] = [:]
  let limit: Limit
  let rule: PolicyRule

  func applies(to path: String) -> Bool {
    scope.contains { path.hasPrefix($0) }
  }

  /// The allowlist entry that admits `path`, if any.
  func allowance(for path: String) -> String? {
    allowed.keys.first { path.hasPrefix($0) }
  }

  func matches(
    _ lines: [SourceLine], at index: Int, expression: Regex<AnyRegexOutput>?
  ) -> Bool {
    let line = lines[index]
    let text = reads == .code ? line.code : line.unquoted
    guard needles.contains(where: { text.containsBytes($0) }) else { return false }
    guard !unless.contains(where: { text.containsBytes($0) }) else { return false }
    if let expression, !text.contains(expression) { return false }
    switch context {
    case .none:
      return true
    case .uncommented(let above):
      let first = max(lines.startIndex, index - above)
      return lines[first...index].allSatisfy {
        $0.comment.trimmingCharacters(in: .whitespaces).isEmpty
      }
    case .followedWithin(let count, let wanted):
      let last = min(lines.endIndex - 1, index + count)
      return lines[index...last].contains { later in
        wanted.contains { later.unquoted.containsBytes($0) }
      }
    }
  }
}

/// What one row found across the corpus.
struct Findings: Sendable {
  var counted: [Offense] = []
  /// The allowlist entries that admitted at least one line.
  var allowedHits: Set<String> = []
}

struct ScanFailure: Error, Sendable, CustomStringConvertible {
  let description: String
}

extension String {
  /// Whether the UTF-8 bytes of `needle` appear in this string: a byte search, which is what
  /// lets the table skip a file in one call rather than walking its lines.
  fileprivate func containsBytes(_ needle: String) -> Bool {
    var haystack = self
    var needle = needle
    return haystack.withUTF8 { text in
      needle.withUTF8 { wanted in
        guard !wanted.isEmpty else { return true }
        guard text.count >= wanted.count, let base = text.baseAddress,
          let probe = wanted.baseAddress
        else { return false }
        return memmem(base, text.count, probe, wanted.count) != nil
      }
    }
  }
}
