//  MCPLayeringPolicyTests
//  The MCP module writes no SQL, and nothing re-exports a database module to it.
//
//  An assistant's read is the read with the most to get wrong and the least supervision: a
//  requested chat identifier has to be resolved by the match plan rather than compared, text
//  has to come from the body rather than the column macOS 26 leaves empty, a search has to
//  be widened by the index, and none of it may reach an attachment's file. The interfaces
//  already do each of those. A query written in `Sources/BBMCP` would be a second read path
//  that has to relearn them, behind a door whose caller is a model following instructions it
//  read in a message.
//
//  The package graph holds most of that. `BBMCP` takes the row types and the filter vocabulary
//  from `BBIMessageModel`, and `mcp-reads-through-the-interfaces` in
//  `Tools/package-graph/check.py` refuses it an edge to `BBIMessage`, `BBPersistence`,
//  `BBAppStore` or GRDB; the drift check refuses an import without an edge, so no reader and
//  no database handle is a name it can write. What the graph cannot see is the two ways round
//  that, and they are what this scan holds:
//
//  - **SQL in the module's own text.** Swift resolves a member of a value whose type comes from
//    a module this one does not import, so a handle an interface ever returned would be
//    callable here with no import at all. The statement it ran is the trace left in the source.
//  - **A re-export.** An `@_exported import` of a refused module, anywhere under `Sources/`,
//    hands its declarations to every importer without an edge the graph could refuse.

import BBTestCore
import Testing

@Suite("The MCP module reads through the interfaces")
struct MCPLayeringPolicyTests {

  static let noSQL = PolicyRule(
    rule: "Nothing under `Sources/BBMCP` writes SQL; a read tool is one interface call and a "
      + "projection, and the module cannot import a reader or a database handle.",
    fix: "Ask the interface (`ChatInterface`, `MessageReader`, `ContactInterface`) from "
      + "`InterfaceDataSource`, adding the read to the interface if it does not have one.",
    home: #"docs/TESTING.md, "Source-scanning policy tests read through one scanner""#)

  static let noReexport = PolicyRule(
    rule: "No module re-exports a module `mcp-reads-through-the-interfaces` refuses the MCP "
      + "endpoint (`BBIMessage`, `BBPersistence`, `BBAppStore`, GRDB).",
    fix: "Import the module where it is used instead; a type the MCP tools need goes in "
      + "`BBIMessageModel` or behind an interface.",
    home: #"docs/TESTING.md, "Source-scanning policy tests read through one scanner""#)

  nonisolated(unsafe) private static let query = try! SourceScanner.regex(
    #"\bsql:|\bSELECT\s|\bFROM\s+(message|chat|handle|attachment)\b"#)

  /// Whether a line of code is the shape of a query.
  private static func isSQL(_ code: String) -> Bool { code.contains(query) }

  /// Whether a line re-exports a module the MCP endpoint may not link, whole or one symbol.
  ///
  /// The module name ends at anything but a word character rather than at `\b`: Swift's
  /// default word boundary is Unicode's, which runs `BBPersistence.ReadOnlyDatabase` together
  /// as one word.
  ///
  /// The substring test first is the whole cost of the scan. The regex cannot match a line
  /// without `@_exported`, and run on every code line under `Sources/` it took 20 seconds, the
  /// longest test in the suite; almost no line has the attribute.
  private static func reexportsADatabase(_ code: String) -> Bool {
    guard code.contains("@_exported") else { return false }
    return code.contains(
      #/@_exported\s+import\s+(\w+\s+)?(BBIMessage|BBPersistence|BBAppStore|GRDB)(?!\w)/#)
  }

  @Test("No file in the MCP module writes SQL")
  func noSQLInTheModule() throws {
    let files = try SourceScanner.swiftFiles(under: "Sources/BBMCP", minimum: 8)
    var offenses: [Offense] = []
    var interfaceImports = 0
    let interfaceImport = try SourceScanner.regex(#"\bimport\s+BBInterfaces\b"#)
    for file in files {
      for line in file.codeLines {
        if line.code.contains(interfaceImport) { interfaceImports += 1 }
        if Self.isSQL(line.code) { offenses.append(Offense(file, line)) }
      }
    }
    #expect(
      interfaceImports >= 1,
      "no file under Sources/BBMCP imports BBInterfaces; the scan is not reading the module")
    #expect(offenses.isEmpty, Self.noSQL.comment(offenses))
  }

  @Test("No module re-exports a database module")
  func noReexportedDatabase() throws {
    let files = try SourceScanner.swiftFiles(under: "Sources", minimum: 500)
    var offenses: [Offense] = []
    for file in files {
      for line in file.codeLines where Self.reexportsADatabase(line.code) {
        offenses.append(Offense(file, line))
      }
    }
    #expect(offenses.isEmpty, Self.noReexport.comment(offenses))
  }

  @Test("The scans recognize each thing they refuse")
  func recognizesOffenders() {
    let sql = [
      "try db.execute(sql: query)", #"let query = "SELECT guid FROM message""#,
      #"let join = "FROM chat JOIN handle""#,
    ]
    for line in sql {
      #expect(Self.isSQL(line), "not refused: \(line)")
    }
    for line in ["import BBIMessageModel", "query.filters = [.textContains(text)]"] {
      #expect(!Self.isSQL(line), "refused: \(line)")
    }
    let reexports = [
      "@_exported import BBIMessage", "@_exported import struct BBPersistence.ReadOnlyDatabase",
      "@_exported import GRDB",
    ]
    for line in reexports {
      #expect(Self.reexportsADatabase(line), "not refused: \(line)")
    }
    let allowed = [
      "import BBIMessage", "@_exported import BBIMessageModel",
      "@_exported import struct BBSettings.PasswordPolicy",
    ]
    for line in allowed {
      #expect(!Self.reexportsADatabase(line), "refused: \(line)")
    }
  }
}
