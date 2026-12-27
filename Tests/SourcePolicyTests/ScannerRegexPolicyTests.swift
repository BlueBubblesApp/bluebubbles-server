//  ScannerRegexPolicyTests
//  Every regular expression a test builds has simple word boundaries.
//
//  Swift's `Regex` defaults to Unicode word boundaries (UAX #29), under which a `.` between
//  letters or digits does not end a word: `store.get`, `BBAppleScript.AppleScriptRunner` and
//  `1000.0` are each one word. So `\bget\(` misses `store.get(`, `\bAppleScriptRunner\b`
//  misses the qualified name, and `\.token\b` misses `minted.token.count`. Every pattern in
//  this tree is written for the `\w`/`\W` transitions a reader expects, and a scanner built
//  with the default passes on a tree full of the thing it refuses, which is the failure this
//  repository rates most expensive. Nothing at the call site shows it.
//
//  So there is one constructor, `SourceScanner.regex(_:)`, which sets simple boundaries, and
//  this suite holds every test to it: no regex built any other way, and no `\b` in a regex
//  literal (a literal has to be told too, and a string through the constructor cannot forget).

import BBTestCore
import Testing

@Suite("Test regexes use simple word boundaries")
struct ScannerRegexPolicyTests {

  static let oneConstructor = PolicyRule(
    rule: "A test builds a regular expression from a string only through "
      + "`SourceScanner.regex(_:)`, which sets simple word boundaries.",
    fix: "Replace the `Regex` initializer with `SourceScanner.regex(_:)`.",
    home: "Tests/SourcePolicyTests/ScannerRegexPolicyTests.swift, its header")

  static let noBoundaryInLiterals = PolicyRule(
    rule: "A regex literal in a test never uses `\\b`, whose default Unicode meaning does not "
      + "break a word at a dot.",
    fix: "Write the pattern as a string and build it with `SourceScanner.regex(_:)`.",
    home: "Tests/SourcePolicyTests/ScannerRegexPolicyTests.swift, its header")

  /// The constructor itself, and this file, whose last test builds the default on purpose to
  /// show what it misses.
  static let exempt: Set<String> = [
    "Tests/BBTestCore/SourceScanner.swift",
    "Tests/SourcePolicyTests/ScannerRegexPolicyTests.swift",
  ]

  @Test("No test builds a regex except through SourceScanner.regex")
  func oneDoor() throws {
    let files = try SourceScanner.swiftFiles(under: "Tests", minimum: 200)
      .filter { !Self.exempt.contains($0.path) }
    // `unquoted`: a pattern that spells the initializer inside a string is not a call.
    let offenses = SourceScanner.offenses(in: files) { _, line in
      line.unquoted.contains("Regex(") && !line.unquoted.contains("SourceScanner.regex(")
    }
    #expect(offenses.isEmpty, Self.oneConstructor.comment(offenses))
  }

  @Test("No regex literal in a test uses a word boundary")
  func noBoundaryInALiteral() throws {
    let files = try SourceScanner.swiftFiles(under: "Tests", minimum: 200)
    // A string's contents are gone from `unquoted`, and a comment from every form, so a
    // `\b` left in the code is in a regex literal.
    let offenses = SourceScanner.offenses(in: files) { _, line in
      line.unquoted.contains(#"\b"#)
    }
    #expect(offenses.isEmpty, Self.noBoundaryInLiterals.comment(offenses))
  }

  /// What the suite exists for, measured: the default misses after a dot, the door does not.
  @Test("The constructor matches a boundary after a dot, and the default does not")
  func constructorUsesSimpleBoundaries() throws {
    let pattern = #"\bget\("#
    #expect("store.get(x)".contains(try SourceScanner.regex(pattern)))
    #expect(!"store.get(x)".contains(try Regex(pattern)))
  }
}
