//  ToolStoreIsolationPolicyTests
//  No test reaches the real managed-tools directory.
//
//  `ToolManager()` and `ToolStore()` default to `~/Library/Application Support/
//  bluebubbles-server/Tools`, which they read AND write, and a default `ToolDiscovery` probes
//  whatever binaries this Mac has installed. The replay harness built one that way, so running
//  the suite could rewrite the developer's own tunnel state, and its result depended on the
//  machine. Every test builds its store on a temporary root; this scan holds that.

import BBTestCore
import Testing

@Suite("Tests keep off the real tool store")
struct ToolStoreIsolationPolicyTests {

  static let temporaryRoot = PolicyRule(
    rule: "A test never builds a `ToolManager` or `ToolStore` on its default location, which is "
      + "the real managed-tools directory it would read and write.",
    fix: "Pass a `ToolStore` built on a temporary root.",
    home: #"docs/TESTING.md, "Source-scanning policy tests read through one scanner""#)

  @Test("No test builds a ToolManager or ToolStore on its default location")
  func noDefaultToolStore() throws {
    let pattern = try SourceScanner.regex(#"\bTool(Manager|Store)\(\s*\)"#)
    // This file spells the shape it refuses.
    let files = try SourceScanner.swiftFiles(under: "Tests", minimum: 101)
      .filter { $0.name != "ToolStoreIsolationPolicyTests.swift" }
    let offenses = SourceScanner.offenses(in: files) { _, line in line.code.contains(pattern) }
    #expect(offenses.isEmpty, Self.temporaryRoot.comment(offenses))
  }
}
