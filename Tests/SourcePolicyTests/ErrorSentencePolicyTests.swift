//  ErrorSentencePolicyTests
//  What an error says to a person comes from `DiagnosticText.sentence(for:)`, not from a
//  property read beside it.
//
//  `localizedDescription` is step three of that function, and read on its own it is the step
//  that fails: on one of our enums it is Foundation's placeholder, "The operation couldn't be
//  completed. (BBPrivateAPI.PrivateAPIError error 2.)", which says less than the value. The
//  function knows when to skip it. Every hand-written read was a fourth copy of a rule that
//  has one home.

import BBTestCore
import Foundation
import Testing

@Suite("Error sentences")
struct ErrorSentencePolicyTests {

  static let oneDoor = PolicyRule(
    rule: "Error text a person will read comes from `DiagnosticText.sentence(for:)`, never from "
      + "a `localizedDescription` read beside it.",
    fix: "Replace the `localizedDescription` read with `DiagnosticText.sentence(for:)`, or list "
      + "the file in `allowed` with the reason the read is not a sentence for a person.",
    home:
      #"CLAUDE.md, "Error text a person will read goes through `DiagnosticText.sentence(for:)`""#)

  private static let allowed: [String: String] = [
    "Sources/BBCore/BBError.swift": "`DiagnosticText` itself",
    "Sources/BBTooling/ReleaseResolver.swift":
      "the reason inside a typed error, which renders it through its own `body`",
  ]

  @Test("No localizedDescription read outside DiagnosticText")
  func sentencesGoThroughTheDoor() throws {
    let files = try SourceScanner.swiftFiles(under: "Sources", minimum: 100)
      .filter { Self.allowed[$0.path] == nil }
    let offenses = SourceScanner.offenses(in: files) { _, line in
      line.code.contains(".localizedDescription")
    }
    #expect(offenses.isEmpty, Self.oneDoor.comment(offenses))
  }

  static let noDescribing = PolicyRule(
    rule: "Text a person reads is never `String(describing:)`, which prints a Swift enum "
      + "(`tooPredictable(bits: 34.2, minimum: 60.0)`) at them.",
    fix: "Use `DiagnosticText.sentence(for:)` for an error, or the value's own sentence "
      + "(`description`, `body`, `title`) where it has one.",
    home: "Sources/BlueBubblesApp/CLAUDE.md, "
      + #""Error text goes through `DiagnosticText.sentence(for:)`.""#)

  /// The words that make a line person-facing: an app view, or a string landing in an
  /// alert's title or body, a `Text` or a `Label`. A log's metadata is not person-facing, and
  /// the redaction rule governs it.
  private static let personFacing = [
    "Text(", "Label(", "title:", "body:", "message:", ".alert(", "sentence",
  ]

  @Test("No String(describing:) in text a person reads")
  func noDescribingInPersonFacingText() throws {
    let files = try SourceScanner.swiftFiles(under: "Sources", minimum: 100)
    let offenses = SourceScanner.offenses(in: files) { file, line in
      guard line.code.contains("String(describing:") else { return false }
      return file.path.hasPrefix("Sources/BlueBubblesApp/Views/")
        || Self.personFacing.contains(where: line.code.contains)
    }
    #expect(offenses.isEmpty, Self.noDescribing.comment(offenses))
  }
}
