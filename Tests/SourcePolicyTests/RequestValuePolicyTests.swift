//  RequestValuePolicyTests
//  A request boolean or integer is read through `RequestValues`, never with `.boolValue` or
//  `.intValue` on the raw field.
//
//  `JSONValue.boolValue` and `RequestValues.bool` agree on a JSON body and disagree on a
//  form: a multipart field arrives as the string `"true"`, which `bool` reads as true
//  (`coercingStrings`) and `boolValue` reads as absent, so the route quietly falls back to its
//  default. Eleven handler reads went around the accessor, and a comment above one of them
//  described it as lenient, which it is not. One rule decides what a boolean is; this keeps
//  it the only one.
//
//  `.intValue` on a request field is the same mistake for a number. It answers nil for
//  `"25"` and for `25.0`, both of which the reference's `numeric` rule passes and its
//  routers read with `parseInt`, so `/message/query`, `/chat/query` and `/handle/query`
//  served their default page to a client that had asked for 25 rows.
//
//  The boolean scan reads the handlers and the v1 mappers in `BBInterfaces` (each
//  `<Type>+V1.swift`), because a mapper is where a request body becomes a typed request; the
//  integer scan reads the whole of `BBInterfaces`, the query parsers included. The integer
//  match is the field read itself, `x["key"]` followed by the accessor, whatever the receiver
//  is called: keyed on `values` and `body`, a mapper reading `payload["partIndex"]?.intValue`
//  passed.

import BBTestCore
import Foundation
import Testing

@Suite("Handlers read booleans and integers through RequestValues")
struct RequestValuePolicyTests {

  static let booleans = PolicyRule(
    rule: "A request boolean is read through `RequestValues`, never with `.boolValue` on the "
      + "raw field, which reads a form's `\"true\"` as absent.",
    fix: "Use `values.bool(_:)`, or `values.truthy(_:)` where the reference coerces with "
      + "`isTruthyBool`.",
    home: #"Sources/BBHandlers/AGENTS.md, "Reading a request""#)

  static let integers = PolicyRule(
    rule: "A request integer is read through `RequestValues`, never with `.intValue` on the raw "
      + "field, which answers nil for \"25\" and for 25.0.",
    fix: "Use `values.parsedInteger(_:)` or `JSONValue.parsedInteger` where the reference reads "
      + "it with `parseInt`, or `values.int(_:)` where it does not.",
    home: #"Sources/BBHandlers/AGENTS.md, "Reading a request""#)

  /// Files allowed a `.boolValue`, with the reason. Empty: there is no read that needs one.
  /// A value that is not a request field (a stored record, a helper reply) belongs in the
  /// interface layer rather than here.
  private static let exempt: [String: String] = [:]

  /// Files whose keyed `.intValue` reads are not of a request, with what they read instead.
  private static let notRequestIntegers: [String: String] = [
    "Sources/BBInterfaces/ScheduleInterface+Recurrence.swift":
      "a stored schedule's interval, which the create route already validated",
    "Sources/BBInterfaces/AppBalloonInterface.swift":
      "a field inside a decoded poll payload, read only to name what the payload is missing",
    "Sources/BBInterfaces/PushInterface.swift":
      "the project number in a Google configuration file, read as a string or a number",
  ]

  /// The handlers and the v1 mappers beside the interfaces they build requests for.
  private static func requestReaders() throws -> [SourceFile] {
    let handlers = try SourceScanner.swiftFiles(under: "Sources/BBHandlers", minimum: 11)
    let mappers = try SourceScanner.swiftFiles(under: "Sources/BBInterfaces", minimum: 29)
      .filter { $0.name.hasSuffix("+V1.swift") }
    #expect(mappers.count >= 3, "only \(mappers.count) v1 mappers found")
    return handlers + mappers
  }

  @Test("No handler or v1 mapper reads a boolean with `.boolValue`")
  func noRawBooleanReads() throws {
    let offenses = SourceScanner.offenses(in: try Self.requestReaders()) { file, line in
      Self.exempt[file.path] == nil && line.code.contains(".boolValue")
    }
    #expect(offenses.isEmpty, Self.booleans.comment(offenses))
  }

  /// The shape is a field read by key, `values["limit"]`, `body["limit"]` or a mapper's
  /// `payload["partIndex"]`, followed by `.intValue`, anywhere in the handlers or the
  /// interfaces. Other `.intValue` reads (a contact id echoed as a string, a helper reply) do
  /// not index a body by key and are not matched; a keyed read that is not of a request is
  /// in `notRequestIntegers` with what it reads.
  @Test("No handler or interface reads a request integer with `.intValue`")
  func noRawIntegerReads() throws {
    let files = try SourceScanner.swiftFiles(
      under: "Sources/BBHandlers", "Sources/BBInterfaces", minimum: 40
    )
    .filter { Self.notRequestIntegers[$0.path] == nil }
    let rawRead = try SourceScanner.regex(#"\["[^"]+"\]\??\.intValue"#)
    let offenses = SourceScanner.offenses(in: files) { _, line in
      line.code.contains(rawRead)
    }
    #expect(offenses.isEmpty, Self.integers.comment(offenses))
  }

  @Test("Every file whose integer reads are not a request's still has one")
  func integerExemptionsAreLive() throws {
    let rawRead = try SourceScanner.regex(#"\["[^"]+"\]\??\.intValue"#)
    for (path, reason) in Self.notRequestIntegers.sorted(by: { $0.key < $1.key }) {
      let file = try SourceScanner.file(path)
      #expect(
        file.codeLines.contains { $0.code.contains(rawRead) },
        "\(path) is exempt (\(reason)) but reads no keyed integer; remove it")
    }
  }
}
