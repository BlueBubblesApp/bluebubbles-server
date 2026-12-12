//  CompositionRootImportPolicyTests
//  A suite in `CompositionTests` is about the composition root, so it imports it.
//
//  `CompositionTests` is for what no single module can check: that the root wires something
//  up, that services start in order, that a request survives the whole stack. It is also the
//  target with the widest dependency list in the package, so the test selector runs it for a
//  change to almost anything, and a suite that needs one module and lives here makes that
//  module's own loop slower and its failure point at the wiring instead of at the module.
//  Neither the listener harness nor the fakes are a reason to be here: the harness is
//  `BBTestHTTP` and the fakes are `BBTestSupport`, both linkable from any test target.
//
//  So every file here imports `BlueBubblesServerCore` AND names a type the root declares at
//  the top level, or is listed below with the reason it stays. The import alone is not the
//  rule: a suite can import the root out of habit, name nothing in it, and pass while it
//  exercises one module. An entry that starts importing the root, or whose file
//  is gone, fails too, so the list only shrinks.

import BBTestCore
import Foundation
import Testing

@Suite("Composition suites import the composition root")
struct CompositionRootImportPolicyTests {

  static let importsTheRoot = PolicyRule(
    rule: "A file in Tests/CompositionTests imports BlueBubblesServerCore: a suite that needs "
      + "one module belongs in that module's test target.",
    fix: "Move the suite to `<Module>Tests` (a listener comes from BBTestHTTP, a fake from "
      + "BBTestSupport), or list it in `staysWithoutTheRoot` with the reason.",
    home: #".claude/docs/workflow.md, "One rule: a unit test goes in `<Module>Tests`.""#)

  static let namesTheRoot = PolicyRule(
    rule: "A file in Tests/CompositionTests names a type BlueBubblesServerCore declares: a suite "
      + "that imports the root and names nothing in it exercises some other module.",
    fix: "Move the suite to the target of the module it exercises, or list it in "
      + "`staysWithoutTheRoot` with the reason.",
    home: #".claude/docs/workflow.md, "One rule: a unit test goes in `<Module>Tests`.""#)

  /// The files that stay without importing the root, each with its reason.
  static let staysWithoutTheRoot: [String: String] = [
    "Tests/CompositionTests/LegacyPathAgreementTests.swift":
      "Holds four modules (settings, persistence, push and the system paths) to one legacy "
      + "path: the agreement is between them, so no one module's target owns it."
  ]

  private static func importsRoot(_ file: SourceFile) -> Bool {
    file.lines.contains { line in
      let code = line.code.trimmingCharacters(in: .whitespaces)
      return code == "import BlueBubblesServerCore"
        || code == "@testable import BlueBubblesServerCore"
    }
  }

  /// The types the root declares at column zero: the context, the composition, its services
  /// and its collaborators. A nested type is reached through one of these.
  private static func rootTypes() throws -> Set<String> {
    let declaration =
      /^(?:(?:public|package|internal|final|actor|@MainActor|nonisolated) )*(?:struct|class|enum|actor|protocol|typealias) ([A-Z][A-Za-z0-9_]*)/
    var names: Set<String> = []
    for file in try SourceScanner.swiftFiles(under: "Sources/BlueBubblesServerCore", minimum: 50) {
      for line in file.lines {
        guard line.code.first?.isLetter == true || line.code.first == "@" else { continue }
        if let match = try? declaration.firstMatch(in: line.code) {
          names.insert(String(match.1))
        }
      }
    }
    return names
  }

  @Test("Every file in CompositionTests names something the composition root declares")
  func everySuiteNamesTheRoot() throws {
    let names = try Self.rootTypes()
    #expect(names.count > 80, "the scan found too few root types to mean anything")
    let identifier = /[A-Z][A-Za-z0-9_]*/
    let files = try SourceScanner.swiftFiles(under: "Tests/CompositionTests", minimum: 50)
    let offenders =
      files
      .filter { Self.staysWithoutTheRoot[$0.path] == nil }
      .filter { file in
        !file.lines.contains { line in
          line.code.matches(of: identifier).contains { names.contains(String($0.output)) }
        }
      }
      .map { "\($0.path): names no type BlueBubblesServerCore declares" }
    #expect(offenders.isEmpty, Self.namesTheRoot.comment(offenders))
  }

  @Test("Every file in CompositionTests imports the composition root, or says why not")
  func everySuiteImportsTheRoot() throws {
    let files = try SourceScanner.swiftFiles(under: "Tests/CompositionTests", minimum: 50)
    let offenders =
      files
      .filter { !Self.importsRoot($0) && Self.staysWithoutTheRoot[$0.path] == nil }
      .map { "\($0.path): does not import BlueBubblesServerCore" }
    #expect(offenders.isEmpty, Self.importsTheRoot.comment(offenders))

    let byPath = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0) })
    var stale: [String] = []
    for (path, reason) in Self.staysWithoutTheRoot.sorted(by: { $0.key < $1.key }) {
      #expect(reason.count > 40, "\(path) is listed for no stated reason")
      guard let file = byPath[path] else {
        stale.append("\(path) is listed and does not exist: delete the entry")
        continue
      }
      if Self.importsRoot(file) {
        stale.append("\(path) imports the root now: delete the entry")
      }
    }
    #expect(stale.isEmpty, Self.importsTheRoot.comment(stale))
  }
}
