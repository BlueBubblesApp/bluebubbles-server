//  DaemonLedgerPolicyTests
//  No code reaches the daemon ledger except the one the composition root built.
//
//  The ledger is a file the next server start reads and SIGTERMs every pid in. A
//  process-wide default for it named the real installation's file, so anything that said
//  nothing (a tunnel factory, a test) recorded into the list a real server reaps from. The
//  root builds one per server and passes it down; this scan keeps a default from coming back.

import BBTestCore
import Testing

@Suite("The daemon ledger is injected")
struct DaemonLedgerPolicyTests {

  static let home =
    #"docs/agents/decisions/services.md, "A daemon never outlives the server unnoticed""#

  static let injectedLedger = PolicyRule(
    rule: "Nothing declares or reaches a process-wide daemon ledger: the one the composition "
      + "root built is passed to whatever spawns.",
    fix: "Take the ledger the caller was given instead of a `.shared` default.",
    home: home)

  static let oneLedgerFile = PolicyRule(
    rule: "Only the composition root names the installation's ledger file.",
    fix: "Build the ledger in `ServerComposition` and pass it down.",
    home: home)

  @Test("Nothing declares or reaches a process-wide daemon ledger")
  func noSharedLedger() throws {
    let pattern = try SourceScanner.regex(#"DaemonLedger\.shared|ledger:\s*\.shared"#)
    let declaration = try SourceScanner.regex(#"static\s+(let|var)\s+shared\b"#)
    // This file spells the shapes it refuses.
    let files = try SourceScanner.swiftFiles(under: "Sources", "Tests", minimum: 1000)
      .filter { $0.name != "DaemonLedgerPolicyTests.swift" }
    let offenses = SourceScanner.offenses(in: files) { file, line in
      line.code.contains(pattern)
        || (file.name == "DaemonLedger.swift" && line.code.contains(declaration))
    }
    #expect(offenses.isEmpty, Self.injectedLedger.comment(offenses))
  }

  /// The installation's ledger file is named in exactly one place.
  @Test("Only the composition root builds a ledger on the support directory")
  func onlyTheRootNamesTheRealFile() throws {
    let files = try SourceScanner.swiftFiles(under: "Sources", minimum: 500)
    // The root is one type split across extension files, so the exemption is the family.
    let root = Set(
      try SourceScanner.family(
        "Sources/BlueBubblesServerCore/Composition/ServerComposition.swift"
      ).map(\.path))
    let offenses = SourceScanner.offenses(in: files) { file, line in
      line.code.contains("\"daemons.json\"") && !root.contains(file.path)
    }
    #expect(offenses.isEmpty, Self.oneLedgerFile.comment(offenses))
  }
}
