//  FunctionComplexityPolicyTests
//  A function stays small enough to read whole, and one that is already too large may not
//  grow.
//
//  A change that is patched in rather than designed in usually lands as one more branch in a
//  function that already works: another `if`, another `guard`, another level of nesting, or
//  another parameter with a default so the existing callers keep compiling. No line of it is
//  wrong, so no line rule sees it; what changes is the function. So every `func`, `init` and
//  `subscript` body under `Sources/` and `Helper/` is measured five ways, each with a limit
//  (`Metric`):
//
//  - LINES: the lines of its body that hold code, comments and blank lines left out;
//  - DECISIONS: one, plus each `if`, `guard`, `for`, `while`, `catch`, `&&` and `||` in its
//    body: a count of the paths through it. A switch `case` is not counted: a flat switch
//    reads easily and adding a case is how a dispatcher is meant to grow, and a long one is
//    still caught by its lines and its nesting;
//  - NESTING: the deepest brace inside its body, closures included;
//  - PARAMETERS: how many it takes;
//  - FLAGS: how many of those are a `Bool` with a default, the parameter added so that the
//    callers written before it keep compiling while the function grows a second behavior.
//
//  An `init` is measured for neither of the last two: a value's initializer takes one
//  parameter per stored property, and a stored property's default is its shape, not an
//  accretion.
//
//  A function over a limit today is recorded in `Tools/complexity/baseline.json` with its
//  measure, and the record is a ceiling for that function alone. A count of offenders would
//  let a 150-line function become a 170-line one with nothing failing, and that function is
//  where the next patch goes. A record is a ceiling, like every ceiling here: it fails only
//  when the function grows past it. A function that shrinks, falls under the limit or is
//  deleted passes with its record unchanged, so an improvement never turns the build red;
//  `BB_LOWER_COMPLEXITY_BASELINE=1` tidies the file when you want the slack back.
//
//  Every record also says what it is, because the two kinds look the same in the file and
//  call for opposite things. `kind` is `whole` for a function that is long by nature and
//  stays so (a dispatch table, a state machine, declarative data, a byte-level parser, a
//  numeric kernel, a released migration step), or `debt` for one that should be split; its
//  `reason` is one sentence about that function: why splitting would scatter it, or where the
//  seam is. A record without both fails, and a function that grows past its record is told
//  which kind it is: split debt, and raise a whole record only by hand, saying why.
//
//  `BB_LOWER_COMPLEXITY_BASELINE=1` rewrites the file with each record lowered to its measure
//  and the ones under the limit removed, keeping each kind and reason. It never adds a
//  function or raises a record: that is a hand edit, visible in the diff and counted by
//  `ExceptionBudgetTests`. With no file at all it records every function over a limit as
//  `debt` with an empty reason, which is how the baseline is re-established and which fails
//  until a person has classified each one: nothing writes a reason.
//
//  A computed property (a SwiftUI `body` among them) and a closure stored in a property are
//  not measured: what grows in a view is held by the app's own view rules. A function is
//  named by its type, its name and its argument labels, and an overload that shares all
//  three takes `#2`, `#3` in source order.

import BBTestCore
import Foundation
import Testing

@Suite("Function complexity")
struct FunctionComplexityPolicyTests {

  static let baselinePath = "Tools/complexity/baseline.json"
  static let home = #"docs/TESTING.md, "Function complexity""#

  static let withinLimits = PolicyRule(
    rule: "A function's body holds at most 60 lines of code, 15 decisions and 5 levels of "
      + "nesting, and a function takes at most 6 parameters and no `Bool` with a default; one "
      + "over a limit today is held at its recorded measure.",
    fix: "Split the function along the seams it already has: a function per branch, a type "
      + "for the parameters that travel together, a second function or an enum naming each "
      + "behavior in place of a flag. A record in `Tools/complexity/baseline.json` is raised "
      + "only by hand, with the reason in the change.",
    home: home)

  static let recordsWellFormed = PolicyRule(
    rule: "Each record in `Tools/complexity/baseline.json` holds at least one measure, and "
      + "each measure is a metric this suite knows.",
    fix: "Correct the metric's name, or run this suite with `BB_LOWER_COMPLEXITY_BASELINE=1`, "
      + "which rewrites the file from what it measures.",
    home: home)

  static let recordsClassified = PolicyRule(
    rule: "Each record in `Tools/complexity/baseline.json` has a `kind`, `whole` for a function "
      + "that is long by nature and stays so or `debt` for one that should be split, and a "
      + "`reason` saying why, for that function.",
    fix: "Read the function and its file's header. Write `whole` with why splitting would "
      + "scatter it, or `debt` with the seam it splits along. Nothing writes a reason for you.",
    home: home)

  /// What a function is measured by, and the most each may be without a record.
  enum Metric: String, CaseIterable, Sendable {
    case lines
    case decisions
    case nesting
    case parameters
    case flags

    var limit: Int {
      switch self {
      case .lines: 60
      case .decisions: 15
      case .nesting: 5
      case .parameters: 6
      case .flags: 0
      }
    }
  }

  /// Whether a recorded function stays as it is or is waiting to be split.
  enum Kind: String, Sendable {
    /// Long by nature: splitting it would scatter one thing across several places.
    case whole
    /// Should be split, along the seam its record's reason names.
    case debt
  }

  /// One function's record: what it is, why, and the measures it is held to.
  struct Record: Codable, Equatable, Sendable {
    /// A `Kind`'s raw value, kept as text so that a record with none, or a misspelled one, is
    /// reported by name rather than failing the decoding of the whole file.
    var kind: String?
    var reason: String?
    /// Metric → the recorded measure.
    var measures: [String: Int]

    /// What is wrong with the record's kind or reason, or nil.
    var classificationProblem: String? {
      guard let kind else { return "no kind; write \"whole\" or \"debt\"" }
      guard Kind(rawValue: kind) != nil else {
        return "kind \"\(kind)\" is neither \"whole\" nor \"debt\""
      }
      guard let reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return "no reason; say why it stays whole, or where it splits"
      }
      return nil
    }
  }

  /// `path` → function → its record.
  typealias Baseline = [String: [String: Record]]

  private static let measures: Result<[FunctionMeasure], ScanFailure> = {
    do {
      let files = try SourceScanner.files(under: ["Sources", "Helper"], minimum: 800)
      let patterns = try FunctionMeasurer.Patterns()
      return .success(try files.flatMap { try FunctionMeasurer.measure($0, patterns) })
    } catch {
      return .failure(ScanFailure(description: "\(error)"))
    }
  }()

  static func baseline() throws -> Baseline {
    let url = Repository.url(baselinePath)
    guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
    return try JSONDecoder().decode(Baseline.self, from: Data(contentsOf: url))
  }

  /// How far the recorded functions are over their limits, summed: the number
  /// `ExceptionBudgetTests` holds, so a record added or raised moves a line there too.
  static func recordedExcess(_ baseline: Baseline) -> Int {
    var excess = 0
    for functions in baseline.values {
      for record in functions.values {
        for (name, value) in record.measures {
          excess += value - (Metric(rawValue: name)?.limit ?? 0)
        }
      }
    }
    return excess
  }

  @Test("No function is over a limit beyond its record")
  func functionsWithinLimits() throws {
    let measures = try Self.measures.get()
    let baseline = try Self.baseline()
    var offenders: [String] = []
    for measure in measures {
      for metric in Metric.allCases {
        guard let value = measure.values[metric], value > metric.limit else { continue }
        let record = baseline[measure.path]?[measure.key]
        let recorded = record?.measures[metric.rawValue]
        if let recorded, value <= recorded { continue }
        offenders.append(
          "\(measure.path):\(measure.line): \(measure.key): \(metric.rawValue) \(value), "
            + "limit \(metric.limit)\(Self.verdict(recorded, kind: record?.kind))")
      }
    }
    #expect(offenders.isEmpty, Self.withinLimits.comment(offenders))
  }

  /// What a function past its record is told, by what the record says it is.
  static func verdict(_ recorded: Int?, kind: String?) -> String {
    guard let recorded else { return "; not recorded" }
    switch kind.flatMap(Kind.init(rawValue:)) {
    case .whole:
      return "; recorded \(recorded). The record says this stays whole; if it should grow, "
        + "raise the record by hand and say why"
    case .debt, nil:
      return "; recorded \(recorded). Split it, it is recorded as debt"
    }
  }

  @Test("Every record has a kind and a reason")
  func recordsAreClassified() throws {
    var offenders: [String] = []
    for (path, functions) in try Self.baseline().sorted(by: { $0.key < $1.key }) {
      for (key, record) in functions.sorted(by: { $0.key < $1.key }) {
        if let problem = record.classificationProblem {
          offenders.append("\(path): \(key): \(problem)")
        }
      }
    }
    #expect(offenders.isEmpty, Self.recordsClassified.comment(offenders))
  }

  @Test("Every record is well formed")
  func recordsAreWellFormed() throws {
    if ProcessInfo.processInfo.environment["BB_LOWER_COMPLEXITY_BASELINE"] == "1" {
      try Self.writeLowered(Self.measures.get())
      return
    }
    var offenders: [String] = []
    for (path, functions) in try Self.baseline().sorted(by: { $0.key < $1.key }) {
      for (key, record) in functions.sorted(by: { $0.key < $1.key }) {
        if record.measures.isEmpty {
          offenders.append("\(path): \(key): no measures; remove the record")
        }
        for name in record.measures.keys.sorted() where Metric(rawValue: name) == nil {
          offenders.append("\(path): \(key): \(name) is not a metric")
        }
      }
    }
    #expect(offenders.isEmpty, Self.recordsWellFormed.comment(offenders))
  }

  /// Lowers every record to its measure and drops the ones within the limit, keeping each
  /// record's kind and reason. Adds nothing, unless there is no baseline at all, when every
  /// function over a limit is written as `debt` with an empty reason for a person to classify.
  private static func writeLowered(_ measures: [FunctionMeasure]) throws {
    let url = Repository.url(baselinePath)
    let bootstrap = !FileManager.default.fileExists(atPath: url.path)
    let existing = try baseline()
    var lowered: Baseline = [:]
    for measure in measures {
      let record = existing[measure.path]?[measure.key]
      let unclassified = Record(kind: Kind.debt.rawValue, reason: "", measures: [:])
      let kept = record.map { Record(kind: $0.kind, reason: $0.reason, measures: [:]) }
      for metric in Metric.allCases {
        guard let value = measure.values[metric], value > metric.limit else { continue }
        let recorded = record?.measures[metric.rawValue]
        guard let ceiling = recorded ?? (bootstrap ? value : nil) else { continue }
        lowered[measure.path, default: [:]][measure.key, default: kept ?? unclassified]
          .measures[metric.rawValue] = min(ceiling, value)
      }
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(lowered)
    data.append(0x0A)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
  }
}

// MARK: - Measuring

/// One function's measures.
struct FunctionMeasure: Sendable {
  let path: String
  /// `Type.name(label:label:)`, with `#2` and onward for an overload sharing all three.
  let key: String
  let line: Int
  let values: [FunctionComplexityPolicyTests.Metric: Int]
}

/// Reads the functions out of a file's code, with comments and string contents already gone
/// (`SourceLine.unquoted`), so a brace or a keyword in either is never counted.
enum FunctionMeasurer {

  struct Unbalanced: Error, CustomStringConvertible {
    let path: String
    var description: String { "\(path): braces do not balance in the code the lexer kept" }
  }

  /// The three expressions a file is read with, compiled once for the whole scan.
  struct Patterns {
    let typeDeclaration: NSRegularExpression
    let functionDeclaration: NSRegularExpression
    let decision: NSRegularExpression
    let flag: NSRegularExpression

    init() throws {
      typeDeclaration = try NSRegularExpression(
        pattern: #"(?<![\w.])(?:struct|class|enum|actor|extension|protocol)\s+([A-Za-z_][\w.]*)"#)
      functionDeclaration = try NSRegularExpression(
        pattern: #"(?<![\w.#])(?:func\s+([A-Za-z_]\w*)|(init)[?!]?|(subscript))"#
          + #"\s*(?:<[^{}()]*>)?\s*\("#)
      decision = try NSRegularExpression(
        pattern: #"(?<![\w.#])(?:if|guard|while|catch)\b|(?<![\w.#])for\b(?!\s*:)|&&|\|\|"#)
      flag = try NSRegularExpression(pattern: #":\s*Bool\??\s*="#)
    }
  }

  /// The keywords that may open the line after a signature, before its body's brace.
  private static let signatureContinuations = ["->", "async", "throws", "rethrows", "where", "{"]

  static func measure(_ file: SourceFile, _ patterns: Patterns) throws -> [FunctionMeasure] {
    let text = file.lines.map(\.unquoted).joined(separator: "\n")
    let units = Array(text.utf16)
    let closing = try closingBraces(units, path: file.path)
    let lineStarts = [0] + units.indices.filter { units[$0] == 0x0A }.map { $0 + 1 }
    func line(of offset: Int) -> Int {
      var low = 0
      var high = lineStarts.count - 1
      while low < high {
        let middle = (low + high + 1) / 2
        if lineStarts[middle] <= offset { low = middle } else { high = middle - 1 }
      }
      return low + 1
    }

    let range = NSRange(location: 0, length: units.count)
    let types: [(name: String, open: Int, close: Int)] = patterns.typeDeclaration.matches(
      in: text, range: range
    ).compactMap { match in
      let name = (text as NSString).substring(with: match.range(at: 1))
      guard !["func", "var", "let", "subscript", "init"].contains(name),
        let open = firstBrace(units, from: match.range.upperBound), let close = closing[open]
      else { return nil }
      return (name, open, close)
    }

    var measures: [FunctionMeasure] = []
    var seen: [String: Int] = [:]
    for match in patterns.functionDeclaration.matches(in: text, range: range) {
      let parametersOpen = match.range.upperBound - 1
      guard let parametersClose = closingParenthesis(units, from: parametersOpen),
        let bodyOpen = bodyBrace(units, after: parametersClose), let bodyClose = closing[bodyOpen]
      else { continue }
      let isInitializer = match.range(at: 2).location != NSNotFound
      let name =
        [1, 2, 3].lazy.map { match.range(at: $0) }.first { $0.location != NSNotFound }
        .map { (text as NSString).substring(with: $0) } ?? "?"
      let parameters = parameterLabels(units, from: parametersOpen + 1, to: parametersClose)
      let owner = types.filter { $0.open < match.range.location && match.range.location < $0.close }
        .max { $0.open < $1.open }
      let base =
        "\(owner.map { "\($0.name)." } ?? "")\(name)(\(parameters.map { "\($0.label):" }.joined()))"
      seen[base, default: 0] += 1
      let key = seen[base] == 1 ? base : "\(base) #\(seen[base] ?? 0)"

      let body = String(
        utf16CodeUnits: Array(units[(bodyOpen + 1)..<bodyClose]), count: bodyClose - bodyOpen - 1)
      var values: [FunctionComplexityPolicyTests.Metric: Int] = [
        .lines: codeLines(body),
        .decisions: 1
          + patterns.decision.numberOfMatches(
            in: body, range: NSRange(location: 0, length: body.utf16.count)),
        .nesting: nesting(units, from: bodyOpen + 1, to: bodyClose),
      ]
      if !isInitializer {
        values[.parameters] = parameters.count
        values[.flags] =
          parameters.filter {
            patterns.flag.firstMatch(
              in: $0.text, range: NSRange(location: 0, length: $0.text.utf16.count)) != nil
          }.count
      }
      measures.append(
        FunctionMeasure(
          path: file.path, key: key, line: line(of: match.range.location), values: values))
    }
    return measures
  }

  /// Each `{` offset mapped to its `}`.
  private static func closingBraces(_ units: [UInt16], path: String) throws -> [Int: Int] {
    var closing: [Int: Int] = [:]
    var open: [Int] = []
    for (index, unit) in units.enumerated() {
      if unit == 0x7B {
        open.append(index)
      } else if unit == 0x7D {
        guard let start = open.popLast() else { throw Unbalanced(path: path) }
        closing[start] = index
      }
    }
    guard open.isEmpty else { throw Unbalanced(path: path) }
    return closing
  }

  /// The first `{` after `start`, unless a `}` comes first.
  private static func firstBrace(_ units: [UInt16], from start: Int) -> Int? {
    var index = start
    while index < units.count {
      if units[index] == 0x7B { return index }
      if units[index] == 0x7D { return nil }
      index += 1
    }
    return nil
  }

  /// The `)` that closes the `(` at `open`, counting every kind of bracket between.
  private static func closingParenthesis(_ units: [UInt16], from open: Int) -> Int? {
    var depth = 0
    for index in open..<units.count {
      switch units[index] {
      case 0x28, 0x5B, 0x7B: depth += 1
      case 0x29, 0x5D, 0x7D:
        depth -= 1
        if depth == 0 { return index }
      default: break
      }
    }
    return nil
  }

  /// The brace that opens the body of the signature ending at `close`, or nil for a
  /// requirement without one: the signature may only continue onto a line that opens with
  /// an effect, a return type, a `where` or the brace, or follows a line ending in a comma.
  private static func bodyBrace(_ units: [UInt16], after close: Int) -> Int? {
    var index = close + 1
    var last: UInt16 = 0x29
    while index < units.count {
      let unit = units[index]
      if unit == 0x7B { return index }
      if unit == 0x7D || unit == 0x3B { return nil }
      if unit == 0x0A {
        var next = index + 1
        while next < units.count, units[next] == 0x20 || units[next] == 0x09 { next += 1 }
        let rest = String(
          utf16CodeUnits: Array(units[next..<min(units.count, next + 8)]),
          count: min(units.count, next + 8) - next)
        if last != 0x2C, !signatureContinuations.contains(where: { rest.hasPrefix($0) }) {
          return nil
        }
      } else if unit != 0x20 && unit != 0x09 {
        last = unit
      }
      index += 1
    }
    return nil
  }

  /// Each parameter between the parentheses, with its argument label: `_`, an external label,
  /// or the name. A comma inside a type's brackets, generics or a closure type is not a
  /// separator, and `->` is not a closing angle bracket.
  private static func parameterLabels(
    _ units: [UInt16], from start: Int, to end: Int
  ) -> [(label: String, text: String)] {
    var segments: [[UInt16]] = [[]]
    var depth = 0
    var index = start
    while index < end {
      let unit = units[index]
      switch unit {
      case 0x2D where index + 1 < end && units[index + 1] == 0x3E:
        segments[segments.count - 1] += [unit, units[index + 1]]
        index += 2
        continue
      case 0x28, 0x5B, 0x7B, 0x3C: depth += 1
      case 0x29, 0x5D, 0x7D, 0x3E: depth -= 1
      case 0x2C where depth == 0:
        segments.append([])
        index += 1
        continue
      default: break
      }
      segments[segments.count - 1].append(unit)
      index += 1
    }
    return segments.compactMap { segment in
      let text = String(utf16CodeUnits: segment, count: segment.count)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { return nil }
      let words = text.split { $0 == " " || $0 == ":" || $0 == "\n" }
      return (words.first { !$0.hasPrefix("@") }.map(String.init) ?? "_", text)
    }
  }

  private static func codeLines(_ body: String) -> Int {
    let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
    // The text after the opening brace and before the closing one shares a line with them.
    return lines.dropFirst().dropLast().filter {
      !$0.trimmingCharacters(in: .whitespaces).isEmpty
    }.count
  }

  private static func nesting(_ units: [UInt16], from start: Int, to end: Int) -> Int {
    var depth = 0
    var deepest = 0
    for index in start..<end {
      if units[index] == 0x7B {
        depth += 1
        deepest = max(deepest, depth)
      } else if units[index] == 0x7D {
        depth -= 1
      }
    }
    return deepest
  }
}
