//  ExpectIdentityPolicyTests
//  No test writes `===` or `!==` directly inside `#expect(...)`.
//
//  Swift 6.3's compiler crashes in SILGen (`Invalid conformance in type-checked AST`) when the
//  `#expect` macro expands an identity comparison (`===` or `!==`) whose operand is an
//  existential or `AnyObject`. A development Mac running a newer Xcode compiles the same line
//  cleanly, so the failure only surfaces minutes into the CI gate.
//
//  Binding the boolean first (`let same = lhs === rhs; #expect(same)`) avoids the macro
//  expansion bug on every toolchain and costs one line. Holding every test under `Tests/` to
//  that form catches the pattern locally before a push without trying to guess which operands
//  are existentials in Swift's type system.

import BBTestCore
import Foundation
import Testing

@Suite("Identity comparisons sit outside #expect")
struct ExpectIdentityPolicyTests {

  static let outsideExpect = PolicyRule(
    rule: "No test writes `===` or `!==` directly inside `#expect(...)`, which crashes Swift 6.3 "
      + "SILGen when an operand is an existential or `AnyObject`.",
    fix: "Bind the comparison to a local `Bool` (`let same = a === b`) and pass that to `#expect`.",
    home: "Tests/SourcePolicyTests/ExpectIdentityPolicyTests.swift, its header")

  @Test("No test passes === or !== directly to #expect")
  func noIdentityInsideExpect() throws {
    let files = try SourceScanner.swiftFiles(under: "Tests", minimum: 200)
    var offenses: [Offense] = []
    for file in files where file.text.contains("===") || file.text.contains("!==") {
      let unquoted = file.lines.map(\.unquoted).joined(separator: "\n")
      for lineNumber in Self.identityLines(in: unquoted) {
        let line = file.lines[lineNumber - 1]
        offenses.append(Offense(path: file.path, line: lineNumber, text: line.text))
      }
    }
    #expect(offenses.isEmpty, Self.outsideExpect.comment(offenses))
  }

  @Test("The detector catches single-line, multi-line and nested #expect identity comparisons")
  func detectorCatchesIdentityChecks() {
    let sample = """
      let same = a === b
      #expect(same)
      #expect(a === b)
      #expect(
        a !== b
      )
      #expect(try #require(x()) === y)
      """
    #expect(Self.identityLines(in: sample) == [3, 4, 7])
  }

  /// 1-based line numbers of `#expect(...)` calls in `unquoted` source whose argument list
  /// contains `===` or `!==`. Comments and string contents are already stripped by `unquoted`.
  static func identityLines(in unquoted: String) -> [Int] {
    var lines: [Int] = []
    var cursor = unquoted.startIndex
    var currentLine = 1

    while let match = unquoted[cursor...].range(of: "#expect") {
      currentLine += unquoted[cursor..<match.lowerBound].count { $0 == "\n" }
      cursor = match.upperBound
      guard let openParen = firstOpenParen(in: unquoted, from: cursor) else { continue }
      let closeParen = matchingCloseParen(in: unquoted, open: openParen)
      let body = unquoted[openParen..<closeParen]
      if body.contains("===") || body.contains("!==") {
        lines.append(currentLine)
      }
    }
    return lines
  }

  private static func firstOpenParen(in text: String, from start: String.Index) -> String.Index? {
    var index = start
    while index < text.endIndex, text[index] == " " || text[index] == "\t" {
      index = text.index(after: index)
    }
    return index < text.endIndex && text[index] == "(" ? index : nil
  }

  private static func matchingCloseParen(in text: String, open: String.Index) -> String.Index {
    var depth = 0
    var index = open
    while index < text.endIndex {
      let character = text[index]
      if character == "(" {
        depth += 1
      } else if character == ")" {
        depth -= 1
        if depth == 0 { return index }
      }
      index = text.index(after: index)
    }
    return text.endIndex
  }
}
