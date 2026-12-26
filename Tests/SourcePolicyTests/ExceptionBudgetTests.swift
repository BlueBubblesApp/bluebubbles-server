//  ExceptionBudgetTests
//  Every exception the build grants is counted here, and a count moves only by an edit to
//  this file.
//
//  Each policy suite holds the tree to a rule, and each has a way out: an allowlist entry
//  with its reason, a `knowinglyInert` field, a SwiftLint disable, a counted ceiling, a
//  baseline record. Each way out is reasonable on its own, and that is the problem. Someone
//  facing a red check chooses between fixing the code and writing an entry whose reason
//  sounds right, and the entry is the smaller diff. Spread over forty lists in thirty files,
//  no reviewer sees the lists grow.
//
//  So each list is a LEDGER below, with its budget, and the budget is a ceiling. One entry
//  more fails until the number here is raised, which puts every new exception in one file a
//  reviewer can watch. Raising a number is allowed: it is a decision, and the change that
//  makes it says why the rule cannot hold.
//
//  One entry fewer passes. A ledger that failed in both directions made every improvement
//  (a function shortened, an exception removed, dead code deleted) fail the build until a
//  bookkeeping line was edited, and the ledgers became the file parallel changes collided
//  in. The cost of a one-way ceiling is slack: an exception removed can be spent again in the
//  same ledger until someone lowers the budget. Lower it when you are here anyway.
//
//  A list this file does not know about would escape it, so a second test looks for them. In
//  every test target, a `static` collection whose name says it is an exception (`vocabulary`)
//  and every `allowed:` or `exempt:` argument must be counted by a ledger, or be listed in
//  `notExceptions` with what it is instead. A list named for what it permits rather than as
//  an exception (`rawConnectionOwners`) is not found that way; it is added here by hand, as
//  the ones below were.

import BBLintConfiguration
import BBTestCore
import Foundation
import Testing

@Suite("Exception budget")
struct ExceptionBudgetTests {

  static let home = #"docs/TESTING.md, "The exception budget""#

  static let budgetHeld = PolicyRule(
    rule: "Every exception the build grants is counted by a ledger in `ExceptionBudgetTests`, "
      + "and no ledger holds more than its budget.",
    fix: "Fix the code so the exception is not needed. If it is needed, raise the ledger's "
      + "budget in the same change and say in that change why the rule cannot hold.",
    home: home)

  static let everyListLedgered = PolicyRule(
    rule: "Every exception list in a test target is counted by a ledger in "
      + "`ExceptionBudgetTests`, so none can grow unseen.",
    fix: "Add a `Ledger` for the list with its current count, or, if it lists something other "
      + "than exceptions, add it to `notExceptions` with what it is.",
    home: home)

  // MARK: - The ledgers

  static let ledgers: [Ledger] = [
    // Exception lists in the policy suites.
    .literal("Tests/SourcePolicyTests/AlertIdentityPolicyTests.swift", "identityFiles", budget: 20),
    .literal("Tests/SourcePolicyTests/AmericanSpellingPolicyTests.swift", "allowed", budget: 14),
    .arguments("Tests/SourcePolicyTests/CodePatternPolicyTests.swift", "allowed", budget: 14),
    .literal(
      "Tests/SourcePolicyTests/CommentReferencePolicyTests.swift", "exemptDocuments", budget: 0),
    // 50: includes JavaScript's `Number`, previously masked by a test literal in
    // `ReferenceCitationPolicyTests`.
    .literal("Tests/SourcePolicyTests/CommentReferencePolicyTests.swift", "external", budget: 50),
    .literal(
      "Tests/SourcePolicyTests/CompositionRootImportPolicyTests.swift", "staysWithoutTheRoot",
      budget: 1),
    .literal("Tests/SourcePolicyTests/ContinuationDeadlinePolicyTests.swift", "allowed", budget: 1),
    .arguments("Tests/SourcePolicyTests/DesignTokenPolicyTests.swift", "except", budget: 2),
    .literal("Tests/SourcePolicyTests/ErrorSentencePolicyTests.swift", "allowed", budget: 2),
    .literal("Tests/SourcePolicyTests/ErrorTypePolicyTests.swift", "allowed", budget: 1),
    .literal(
      "Tests/SourcePolicyTests/FailureTranslationCoverageTests.swift", "knownUncovered", budget: 0),
    .arguments("Tests/SourcePolicyTests/FrontEndPlumbingPolicyTests.swift", "except", budget: 3),
    .literal("Tests/SourcePolicyTests/InterfaceRequestTypePolicyTests.swift", "allowed", budget: 1),
    .literal("Tests/SourcePolicyTests/OutboundHTTPPolicyTests.swift", "allowed", budget: 3),
    .literal(
      "Tests/SourcePolicyTests/OwnedTaskPolicyTests.swift", "bareTaskAllowed", depth: 2, budget: 6),
    .literal("Tests/SourcePolicyTests/PageModelPolicyTests.swift", "allowedFlags", budget: 1),
    .literal("Tests/SourcePolicyTests/PageModelPolicyTests.swift", "allowedSequences", budget: 2),
    .literal("Tests/SourcePolicyTests/ProcessConstructionPolicyTests.swift", "allowed", budget: 2),
    .literal(
      "Tests/SourcePolicyTests/ReferenceCitationPolicyTests.swift", "exemptDocuments", budget: 0),
    .literal("Tests/SourcePolicyTests/RequestValuePolicyTests.swift", "exempt", budget: 0),
    .literal(
      "Tests/SourcePolicyTests/RequestValuePolicyTests.swift", "notRequestIntegers", budget: 3),
    .literal(
      "Tests/SourcePolicyTests/RowSubscriptPolicyTests.swift", "appDatabaseExempt", budget: 6),
    .literal("Tests/SourcePolicyTests/RowSubscriptPolicyTests.swift", "exempt", budget: 1),
    .literal("Tests/SourcePolicyTests/ScannerMessagePolicyTests.swift", "exempt", budget: 3),
    .literal("Tests/SourcePolicyTests/ScannerRegexPolicyTests.swift", "exempt", budget: 2),
    // 12: `AttachmentCacheModel` holds a screen and draws nothing, like `ContactsPageModel`;
    // the section that draws it is scanned.
    .literal("Tests/SourcePolicyTests/ScreenLoadingStatePolicyTests.swift", "exempt", budget: 12),
    .literal("Tests/SourcePolicyTests/ScreenReloadPolicyTests.swift", "allowedFiles", budget: 0),
    .literal("Tests/SourcePolicyTests/ServiceHealthReportingTests.swift", "exempt", budget: 1),
    .literal("Tests/SourcePolicyTests/SettingsWritePolicyTests.swift", "allowed", budget: 2),
    .arguments("Tests/SourcePolicyTests/SharedComponentPolicyTests.swift", "except", budget: 3),
    .arguments("Tests/SourcePolicyTests/SharedUtilityPolicyTests.swift", "allowed", budget: 11),
    .literal("Tests/SourcePolicyTests/SourceSizePolicyTests.swift", "allowed", budget: 0),
    .literal("Tests/SourcePolicyTests/SourceWalkPolicyTests.swift", "exempt", budget: 17),
    .literal("Tests/SourcePolicyTests/TestDataPolicyTests.swift", "exemptAddresses", budget: 2),
    .literal("Tests/SourcePolicyTests/TestDataPolicyTests.swift", "exemptDomains", budget: 5),
    .literal("Tests/SourcePolicyTests/ToolScriptTests.swift", "bundleStageOwners", budget: 3),
    .literal("Tests/SourcePolicyTests/UnarchivePolicyTests.swift", "knowinglyInsecure", budget: 0),
    .arguments("Tests/SourcePolicyTests/ViewPlumbingPolicyTests.swift", "except", budget: 1),

    // Exception lists in the module suites.
    .literal("Tests/BBAuditTests/AuditMetadataRedactionTests.swift", "allowed", budget: 2),
    .literal("Tests/BBCoreTests/SQLPlaceholderPolicyTests.swift", "exempt", budget: 2),
    .literal(
      "Tests/BBHandlersTests/RequestParameterParityTests.swift", "knowinglyInert", budget: 1),
    .literal(
      "Tests/BBHandlersTests/RequestParameterParityTests.swift", "readOutsideTheHandler", budget: 0),
    .literal("Tests/BBHandlersTests/V2ParameterParityTests.swift", "readElsewhere", budget: 7),
    .literal(
      "Tests/BBIMessageTests/ChatDatabaseSafetyTests.swift", "chatDatabaseReaders", budget: 3),
    .literal(
      "Tests/BBIMessageTests/ChatDatabaseSafetyTests.swift", "rawConnectionOwners", budget: 5),
    .literal("Tests/BBOpenAPITests/ResponseBodyTests.swift", "staleRecordings", budget: 1),
    .literal("Tests/BBInterfacesTests/ScheduleWriteShapeTests.swift", "updateAdditions", budget: 4),
    .literal(
      "Tests/CompatibilityTests/DenyListedShapeCoverageTests.swift", "comparedBy", budget: 14),
    .literal("Tests/CompatibilityTests/FixtureReplayTests.swift", "knownSelfRecorded", budget: 23),
    .literal(
      "Tests/CompatibilityTests/ValidationRuleParityTests.swift", "knowinglyDivergent", budget: 2),
    .literal("Tests/CompositionTests/SchemaNamingTests.swift", "booleansBeforeTheRule", budget: 2),
    .literal(
      "Tests/CompositionTests/WatchedSettingsTests.swift", "crossServiceWatches", budget: 12),
    .literal(
      "Tests/CompositionTests/WatchedSettingsTests.swift", "declaredAheadOfItsService", budget: 0),
    .literal("Tests/CompositionTests/WatchedSettingsTests.swift", "readPerUseOrUIOnly", budget: 39),
    // 13: `-[IMChat _supportsSendLater]` and `-[IMChat _supportsPolls]` were pinned after the
    // Sonoma and Sequoia kit runs, and only the next run there can measure them.
    .literal(
      "Tests/HelperTests/PinnedIMCoreRangeTests.swift", "pinnedSinceTheMeasurement", budget: 13),

    // The v1 wire: a field we send that the reference does not.
    .literal("Sources/BBParity/ResponseDiff.swift", "acceptedDifferences", budget: 12),

    // Exceptions kept outside the suites.
    Ledger(name: "counted-pattern ceilings, summed", source: .countedPatternCeilings, budget: 332),
    // 527: the helper's dispatch table is recorded whole, one case per action. The
    // `deny-nickname` action is two lines of it, and the formatting a Send Later edit carries
    // is one.
    Ledger(
      name: "function complexity records, excess summed", source: .complexityExcess, budget: 527),
    Ledger(name: "SwiftLint disable comments", source: .swiftLintDisables, budget: 15),
    Ledger(name: "SwiftLint excluded paths", source: .swiftLintExclusions, budget: 16),
    // 18: includes `SecretSettings.remove`'s `#isolation` parameter, matching `commit`.
    Ledger(name: "Periphery baseline", source: .peripheryBaseline, budget: 18),
    Ledger(
      name: "package-graph LAYER_EXCEPTIONS",
      source: .pythonLiteral(
        "Tools/package-graph/check.py", "LAYER_EXCEPTIONS"), budget: 0),
    // 29: `GET /api/v2/chat/:guid/typing` and `POST /api/v2/chat/:guid/share/contact/decline`
    // are answered by the injected helper, and no recording has been made on a Mac running
    // one since they were added.
    Ledger(
      name: "routes without a fixture", source: .lines("docs/api/uncovered-routes.txt"), budget: 29),
    Ledger(
      name: "header dumps pending", source: .lines("docs/headers/pending-dumps.txt"), budget: 0),
    Ledger(name: "fixture replay baseline", source: .replayBaseline, budget: 27),
    Ledger(name: "fixed sleeps in tests", source: .testSleeps, budget: 77),
  ]

  /// A name the discovery test finds that does not list exceptions, with what it lists.
  static let notExceptions: [String: String] = [
    "Tests/SourcePolicyTests/RowSubscriptPolicyTests.swift: knownAppDatabaseReaders":
      "readers the scan must find, so a rename cannot leave it passing over nothing",
    "Tests/SourcePolicyTests/RowSubscriptPolicyTests.swift: knownReaders":
      "readers the scan must find, so a rename cannot leave it passing over nothing",
  ]

  /// Words that name a list of exceptions, matched anywhere in a `static` declaration's name,
  /// ignoring case.
  static let vocabulary = [
    "allow", "exempt", "knowingly", "accepted", "exclu", "tolerat", "waiv", "ignor",
    "grandfather", "inert", "divergen", "insecure", "excus", "permit", "skip", "pending",
    "baseline", "known", "uncovered", "stale",
  ]

  // MARK: - The tests

  @Test("No ledger is over its budget", arguments: ledgers.map(\.name))
  func ledgerHolds(_ name: String) throws {
    let ledger = try #require(Self.ledgers.first { $0.name == name })
    let count = try ledger.source.count()
    #expect(
      count <= ledger.budget,
      Self.budgetHeld.comment(["\(ledger.name): \(count) counted, budget \(ledger.budget)"]))
  }

  @Test("Every ledger name is distinct")
  func namesAreDistinct() {
    #expect(Set(Self.ledgers.map(\.name)).count == Self.ledgers.count)
  }

  @Test("Every exception list in a test target is counted by a ledger")
  func everyListIsLedgered() throws {
    let counted = Set(Self.ledgers.compactMap(\.source.site))
    let found = try ExceptionListFinder.sites(vocabulary: Self.vocabulary)
    let unledgered = found.subtracting(counted).filter { Self.notExceptions[$0.description] == nil }
    #expect(
      unledgered.isEmpty, Self.everyListLedgered.comment(unledgered.map(\.description).sorted()))
    let stale = Set(Self.notExceptions.keys).subtracting(found.map(\.description))
    #expect(stale.isEmpty, "notExceptions names a list that no longer exists: \(stale.sorted())")
  }
}

// MARK: - Ledgers

/// One list of exceptions, where it is, and how many it may hold.
struct Ledger: Sendable {
  let name: String
  let source: LedgerSource
  let budget: Int

  static func literal(_ path: String, _ property: String, depth: Int = 1, budget: Int) -> Ledger {
    Ledger(
      name: "\(path.split(separator: "/").last ?? ""): \(property)",
      source: .literal(path, property: property, depth: depth), budget: budget)
  }

  static func arguments(_ path: String, _ label: String, budget: Int) -> Ledger {
    Ledger(
      name: "\(path.split(separator: "/").last ?? ""): every `\(label):` argument",
      source: .arguments(path, label: label), budget: budget)
  }
}

/// A declaration the discovery test can find: a file and the name it declares or passes.
struct ListSite: Hashable, Sendable, CustomStringConvertible {
  let path: String
  let name: String
  var description: String { "\(path): \(name)" }
}

enum LedgerSource: Sendable {
  /// The entries of the collection literal a `let` or `var` named `property` is set to,
  /// counted at `depth`: 2 counts the inner entries of a dictionary of dictionaries.
  case literal(String, property: String, depth: Int)
  /// The entries of every collection literal the file passes as `label:`.
  case arguments(String, label: String)
  /// The entries of a Python module-level literal.
  case pythonLiteral(String, String)
  /// The lines of a text file that are neither blank nor a `#` comment.
  case lines(String)
  /// Every `CodePatternPolicyTests` ceiling, added together.
  case countedPatternCeilings
  /// How far each record in the complexity baseline is over its limit, added together.
  case complexityExcess
  /// `swiftlint:disable` comments under `Sources/` and `Helper/`.
  case swiftLintDisables
  /// `excluded` paths on the custom rules in `.swiftlint.yml`.
  case swiftLintExclusions
  /// The declarations `Tools/periphery/baseline.json` accepts as unused.
  case peripheryBaseline
  /// The fixtures `Tests/CompatibilityTests/Fixtures/replay-baseline.json` records as non-matching.
  case replayBaseline
  /// The fixed-sleep ceiling held by `TestSleepCeilingPolicyTests`.
  case testSleeps

  /// The declaration the discovery test matches against, for a list in a Swift file.
  var site: ListSite? {
    switch self {
    case .literal(let path, let property, _): ListSite(path: path, name: property)
    case .arguments(let path, let label): ListSite(path: path, name: label)
    default: nil
    }
  }

  func count() throws -> Int {
    switch self {
    case .literal(let path, let property, let depth):
      return try LiteralCounter.count(
        unquoted: SourceScanner.file(path).lines.map(\.unquoted).joined(separator: "\n"),
        declaration: #"(?<![\w.])(?:let|var)\s+"# + property + #"\b"#, depth: depth, path: path)
    case .arguments(let path, let label):
      let text = try SourceScanner.file(path).lines.map(\.unquoted).joined(separator: "\n")
      return try LiteralCounter.countAll(
        unquoted: text, pattern: #"(?<!let )(?<!var )(?<![\w.])"# + label + #"\s*:\s*(?=\[)"#)
    case .pythonLiteral(let path, let name):
      return try LiteralCounter.count(
        unquoted: LiteralCounter.pythonCode(Repository.read(path)),
        declaration: "(?m)^" + name + #"\b[^=\n]*"#, depth: 1, path: path)
    case .lines(let path):
      return try Repository.read(path).split(separator: "\n").filter {
        let line = $0.trimmingCharacters(in: .whitespaces)
        return !line.isEmpty && !line.hasPrefix("#")
      }.count
    case .countedPatternCeilings:
      return CodePatternPolicyTests.rows.reduce(0) { total, row in
        switch row.limit {
        case .ceiling(let ceiling): total + ceiling
        }
      }
    case .complexityExcess:
      return FunctionComplexityPolicyTests.recordedExcess(
        try FunctionComplexityPolicyTests.baseline())
    case .swiftLintDisables:
      return try SourceScanner.files(under: ["Sources", "Helper"], minimum: 800).reduce(0) {
        total, file in
        guard file.text.contains("swiftlint:disable") else { return total }
        return total + file.lines.filter { $0.comment.contains("swiftlint:disable") }.count
      }
    case .swiftLintExclusions:
      return try LintConfiguration.load().customRules.reduce(0) { $0 + $1.excluded.count }
    case .peripheryBaseline:
      let data = try Data(contentsOf: Repository.url("Tools/periphery/baseline.json"))
      let baseline = try JSONDecoder().decode([String: [[String: String]]].self, from: data)
      return baseline.values.reduce(0) { $0 + $1.count }
    case .replayBaseline:
      struct ReplayBaseline: Decodable { let entries: [String: String] }
      let data = try Data(
        contentsOf: Repository.url("Tests/CompatibilityTests/Fixtures/replay-baseline.json"))
      return try JSONDecoder().decode(ReplayBaseline.self, from: data).entries.count
    case .testSleeps:
      return TestSleepCeilingPolicyTests.ceiling
    }
  }
}

// MARK: - Counting a literal

/// Counts the entries of collection literals in code whose comments and string contents are
/// gone, so a comma or a bracket inside either is never counted.
enum LiteralCounter {

  struct NotFound: Error, CustomStringConvertible {
    let description: String
  }

  /// The entries of the literal after the one match of `declaration` and its `=`.
  static func count(unquoted text: String, declaration: String, depth: Int, path: String)
    throws -> Int
  {
    let expression = try NSRegularExpression(pattern: declaration)
    let units = Array(text.utf16)
    let matches = expression.matches(in: text, range: NSRange(location: 0, length: units.count))
    guard matches.count == 1, let match = matches.first else {
      throw NotFound(description: "\(path): \(matches.count) declarations match \(declaration)")
    }
    var index = match.range.upperBound
    while index < units.count, units[index] != 0x3D { index += 1 }
    index += 1
    while index < units.count, [0x20, 0x09, 0x0A].contains(units[index]) { index += 1 }
    guard index < units.count, [0x5B, 0x7B].contains(units[index]) else {
      throw NotFound(description: "\(path): \(declaration) is not set to a collection literal")
    }
    return entries(units, open: index, depth: depth)
  }

  /// The entries of every literal that follows a match of `pattern`, added together.
  static func countAll(unquoted text: String, pattern: String) throws -> Int {
    let expression = try NSRegularExpression(pattern: pattern)
    let units = Array(text.utf16)
    return expression.matches(in: text, range: NSRange(location: 0, length: units.count))
      .reduce(0) { $0 + entries(units, open: $1.range.upperBound, depth: 1) }
  }

  /// The elements of the literal opening at `open`, at `depth`: a comma at that depth ends
  /// one, and `[:]` holds none.
  static func entries(_ units: [UInt16], open: Int, depth: Int) -> Int {
    var level = 0
    var count = 0
    var pending = false
    for index in open..<units.count {
      let unit = units[index]
      switch unit {
      case 0x28, 0x5B, 0x7B:
        if level == depth { pending = true }
        level += 1
        if level == depth { pending = false }
      case 0x29, 0x5D, 0x7D:
        if level == depth, pending {
          count += 1
          pending = false
        }
        level -= 1
        if level == 0 { return count }
      case 0x2C where level == depth:
        if pending { count += 1 }
        pending = false
      case 0x20, 0x09, 0x0A, 0x0D, 0x3A:
        break
      default:
        if level == depth { pending = true }
      }
    }
    return count
  }

  /// Python source with each comment removed and each string literal emptied, the same
  /// rendering `SourceLine.unquoted` gives Swift.
  static func pythonCode(_ source: String) -> String {
    var output = ""
    var characters = Array(source)[...]
    while let character = characters.first {
      if character == "#" {
        characters = characters.drop { $0 != "\n" }
      } else if character == "\"" || character == "'" {
        let triple = String(repeating: character, count: 3)
        let delimiter = String(characters.prefix(3)) == triple ? triple : String(character)
        characters = characters.dropFirst(delimiter.count)
        while !characters.isEmpty,
          !String(characters.prefix(delimiter.count)).elementsEqual(delimiter)
        {
          if characters.first == "\\" { characters = characters.dropFirst() }
          characters = characters.dropFirst()
        }
        characters = characters.dropFirst(delimiter.count)
        output += "\"\""
      } else {
        output.append(character)
        characters = characters.dropFirst()
      }
    }
    return output
  }
}

// MARK: - Finding the lists

/// The exception lists a test target declares, found by their names.
enum ExceptionListFinder {

  static func sites(vocabulary: [String]) throws -> Set<ListSite> {
    let declaration = try NSRegularExpression(
      pattern: #"^\s*(?:(?:package|private|fileprivate|internal|nonisolated)\s+)*static\s+"#
        + #"(?:let|var)\s+(\w+)\s*(?::\s*([^=]+?))?\s*=\s*(.*)$"#)
    let argument = try NSRegularExpression(
      pattern: #"(?<!let )(?<!var )(?<![\w.])(allowed|exempt\w*|except|knowingly\w*)\s*:\s*\["#)
    var found: Set<ListSite> = []
    for file in try SourceScanner.files(under: ["Tests"], minimum: 200) {
      // Most test files name no exception at all: a byte search skips them before the lexer
      // reads them, which is most of this test's time.
      let lowered = file.text.lowercased()
      guard vocabulary.contains(where: { lowered.contains($0) }) || lowered.contains("except:")
      else { continue }
      for line in file.lines {
        let code = line.unquoted
        let range = NSRange(location: 0, length: code.utf16.count)
        if let match = declaration.firstMatch(in: code, range: range) {
          let text = code as NSString
          let name = text.substring(with: match.range(at: 1))
          let type =
            match.range(at: 2).location == NSNotFound
            ? "" : text.substring(with: match.range(at: 2))
          let value = text.substring(with: match.range(at: 3))
          let isCollection = type.contains("[") || type.hasPrefix("Set<") || value.hasPrefix("[")
          if isCollection, vocabulary.contains(where: { name.lowercased().contains($0) }) {
            found.insert(ListSite(path: file.path, name: name))
          }
        }
        for match in argument.matches(in: code, range: range) {
          found.insert(
            ListSite(path: file.path, name: (code as NSString).substring(with: match.range(at: 1))))
        }
      }
    }
    return found
  }
}
