//  RowSubscriptPolicyTests
//  A database another process writes is read through `MappedRow`, never `row["x"]`.
//
//  SQLite does not enforce a column's declared type, and GRDB's typed `Row` subscript decodes
//  with `try!`, so one cell holding a type that does not convert ends the process. chat.db,
//  the sticker store and the call log are all written by Apple's processes. `MappedRow`
//  (BBPersistence) reads every cell as a `DatabaseValue` and converts it itself, so a bad
//  cell reads as NULL or throws a typed error instead.
//
//  The scan finds its own files: everything that holds the read-only handle, which is how
//  this server opens a database it does not own, together with each one's `+` extensions.
//  A new reader of a foreign store is covered the day it is written.
//
//  The second scan holds `app.db` to the same rule. It is ours, and SQLite still keeps a cell
//  of any type in any column, so a row another build or a hand edit wrote can trap the read;
//  the alerts and the auth-failure ring are restored at launch. It reads every file that
//  imports GRDB, less a named list with the reason for each.

import BBTestCore
import Foundation
import Testing

@Suite("Foreign databases are read through MappedRow")
struct RowSubscriptPolicyTests {

  static let mappedRows = PolicyRule(
    rule: "A database another process writes is read through `MappedRow`, never a raw `Row` "
      + "subscript, which traps on a mistyped cell.",
    fix: "Read the cell through `mapRows(in:)` or `Row.mapped(in:)`.",
    home: #"Sources/BBPersistence/AGENTS.md, "Read every cell through `MappedRow`""#)

  /// Files that hold the handle and may still subscript a row, with the reason.
  private static let exempt: [String: String] = [
    // Introspection: `PRAGMA table_info` and `sqlite_master` are SQLite's own output, whose
    // `name` and `detail` are always TEXT. No other process writes them.
    "Sources/BBPersistence/ReadOnlyDatabase.swift": "SQLite's own catalog, always TEXT"
  ]

  /// The readers the scan must find, so a rename cannot leave it passing over nothing.
  private static let knownReaders = [
    "Sources/BBIMessage/ChatDatabase.swift",
    "Sources/BBIMessage/MessageReads.swift",
    "Sources/BBIMessage/ChangeFeed.swift",
    "Sources/BBIMessage/StickerRepository.swift",
    "Sources/BBSystem/CallHistoryRepository.swift",
  ]

  @Test("No reader of a foreign database subscripts a row by column name")
  func noRawSubscripts() throws {
    let holders = try SourceScanner.swiftFiles(under: "Sources", minimum: 500)
      .filter { file in
        // The handle itself, or a reader over `ChatDatabase`, which reaches it through
        // `ChatDatabaseReader` without naming the type.
        file.codeLines.contains {
          $0.code.contains("ReadOnlyDatabase") || $0.code.contains(": ChatDatabaseReader")
        }
      }
    let readers = try holders.flatMap { try SourceScanner.family($0.path) }
      .filter { Self.exempt[$0.path] == nil }
    let paths = Set(readers.map(\.path))
    for known in Self.knownReaders {
      #expect(paths.contains(known), "\(known) no longer holds the read-only handle")
    }
    #expect(readers.count >= 10, "the scan found only \(readers.count) files")

    let pattern = try SourceScanner.regex(#"(\w|\$0|\))\["[A-Za-z_]+"\]"#)
    let offenses = SourceScanner.offenses(in: readers) { _, line in line.code.contains(pattern) }
    #expect(offenses.isEmpty, Self.mappedRows.comment(offenses))
  }

  // MARK: - The server's own database

  static let appDatabaseRows = PolicyRule(
    rule: "A row of `app.db` read with raw SQL is read through `MappedRow`, never `row[\"x\"]`: "
      + "SQLite keeps a cell of any type in any column, and the typed subscript traps on one "
      + "it cannot convert, which for a table restored at launch is a server that cannot start.",
    fix: "Map the rows with `mapRows(in: .appDatabase)` and skip a row whose required cell "
      + "reads as nil, or read through a record's throwing decode.",
    home: #"Sources/BBPersistence/AppDatabase.swift, `RowSource.appDatabase`"#)

  /// GRDB files that may still subscript a row, each with the reason.
  private static let appDatabaseExempt: [String: String] = [
    "Sources/BBPersistence/ReadOnlyDatabase.swift": "SQLite's own catalog, always TEXT",
    "Sources/BBAppStore/InterfacesSchema.swift":
      "a released migration, which is never edited; it ran once, over rows this server wrote",
    "Sources/BBIMessage/SearchIndexStore.swift":
      "the search index, this server's own derived file, rebuilt from chat.db and never imported",
    "Sources/BBSettings/SettingsRepository.swift":
      "not yet converted: the settings store's reads belong to the settings layer's own change",
    "Sources/BBSettings/LegacyConfigMigration.swift":
      "not yet converted: the Electron server's database, read once when an install is adopted",
    "Sources/BlueBubblesServerCore/Migration/LegacyRecordMigration.swift":
      "not yet converted: the Electron server's database, read once when an install is adopted",
  ]

  /// The readers the scan must find, so a rename cannot leave it passing over nothing.
  private static let knownAppDatabaseReaders = [
    "Sources/BBAppStore/AlertRepository.swift",
    "Sources/BBAppStore/MetricsStore.swift",
    "Sources/BBAuth/AccessControlStore.swift",
  ]

  @Test("No reader of app.db subscripts a row by column name")
  func noRawSubscriptsOnTheAppDatabase() throws {
    let readers = try SourceScanner.swiftFiles(under: "Sources", minimum: 500)
      .filter { file in file.codeLines.contains { $0.code.hasPrefix("import GRDB") } }
    let paths = Set(readers.map(\.path))
    for known in Self.knownAppDatabaseReaders {
      #expect(paths.contains(known), "\(known) no longer reads through GRDB")
    }
    for exempt in Self.appDatabaseExempt.keys {
      #expect(paths.contains(exempt), "\(exempt) is exempt and no longer reads through GRDB")
    }
    #expect(readers.count >= 20, "the scan found only \(readers.count) files")

    // A row named `row`, or a closure's `$0`: the names every reader here gives a GRDB row.
    // Narrower than the foreign-store scan's pattern, because these files also subscript
    // JSON objects and dictionaries by key.
    let pattern = try SourceScanner.regex(#"(\brow|\$0)\["[A-Za-z_]+"\]"#)
    let offenses = SourceScanner.offenses(
      in: readers.filter { Self.appDatabaseExempt[$0.path] == nil }
    ) { _, line in line.code.contains(pattern) }
    #expect(offenses.isEmpty, Self.appDatabaseRows.comment(offenses))
  }
}
