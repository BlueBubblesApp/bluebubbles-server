//  ArchiveContributor
//  A module's share of a server export: the tables it owns, read out and written back as that
//  module's own typed records.
//
//  The counterpart of `SchemaContributor`, and for the same reason. The module that declares
//  a table is the only one that knows what a row of it means: which column is its identity,
//  which may be null, which has a default. An exporter that names another module's tables
//  and copies rows column by column knows none of that, so it carried a contact with no `id`
//  into a restore, and the next contact listing ended the process on it. And it skipped a
//  table it could not find, so a migration renaming one would have silently dropped it from
//  every backup. Here the tables are named once, by their owner, and
//  `ArchiveContributionTests` holds every name to the owner's schema.
//
//  **The archive keeps its format.** A section is still one JSON object of row lists, each
//  row its columns by name with each value in its SQLite storage class (`ArchivedValue`).
//  That is what an archive written by an earlier release holds, and what a person opening
//  one reads. What changed is who reads and writes the rows: the owner decodes each into a
//  record before anything is written, and a row it cannot read refuses the section.

import Foundation
import GRDB

/// A module's decision, table by table, about what a server export carries of its schema.
///
/// Every module whose tables a section carries declares one, whatever shape its sections
/// take: an `ArchiveContributor` for a section of row lists, an `ArchivedTable` per section
/// for one that is an array of archive rows.
package protocol ArchiveAccounting: Sendable {

  /// The module's schema, whose tables this archive accounts for.
  static var schema: any SchemaContributor.Type { get }

  /// Every table of `schema` an export carries.
  static var archivedTables: [String] { get }

  /// Every table of `schema` an export leaves out, with the reason it does.
  ///
  /// Between them, `archivedTables` and this name every table the schema creates, and a name
  /// in either must be a table it creates: a table added or renamed without updating them
  /// fails a test rather than silently dropping from backups.
  static var unarchivedTables: [String: String] { get }
}

/// What a module provides so a server export can carry its tables as one section of row
/// lists.
package protocol ArchiveContributor: ArchiveAccounting {

  /// The section's rows as the archive holds them, read from `db`.
  static func archive(from db: Database) throws -> [String: [ArchivedRow]]

  /// Replaces every row the section covers with `archive`, inside the caller's transaction,
  /// and returns how many records it wrote.
  ///
  /// Every row is decoded into a record BEFORE the first write, so one this version cannot
  /// read throws with the tables as they were.
  static func restore(_ archive: [String: [ArchivedRow]], into db: Database) throws -> Int

  /// How many records a section holds, for a preview: what a person would call one.
  static func recordCount(in archive: [String: [ArchivedRow]]) -> Int
}

/// A database row as plain JSON: its columns by name, each value in its storage class.
///
/// **Each value keeps its storage class.** Reading every column as `String?` trapped:
/// GRDB's subscript is `try! decode`, and an INTEGER column does not decode as text.
package struct ArchivedRow: Codable, Sendable, Equatable {
  package let values: [String: ArchivedValue]

  package init(values: [String: ArchivedValue]) {
    self.values = values
  }

  /// A record's columns, as the record itself would write them.
  package init(_ columns: [String: DatabaseValue]) {
    values = columns.mapValues(ArchivedValue.init)
  }

  package init(from decoder: any Decoder) throws {
    values = try [String: ArchivedValue](from: decoder)
  }

  /// The values as a GRDB row, for a record's decoding initializer.
  package var row: Row {
    Row(values.mapValues { $0.databaseValue as (any DatabaseValueConvertible)? })
  }

  package func encode(to encoder: any Encoder) throws {
    try values.encode(to: encoder)
  }
}

/// One SQLite value, as JSON a person can read.
///
/// Text and NULL are themselves; integers and reals are numbers; a blob is an object naming
/// its encoding, so it cannot be mistaken for text on the way back in.
package enum ArchivedValue: Codable, Sendable, Equatable {
  case null
  case integer(Int64)
  case real(Double)
  case text(String)
  case blob(Data)

  package init(_ value: DatabaseValue) {
    switch value.storage {
    case .null: self = .null
    case .int64(let integer): self = .integer(integer)
    case .double(let real): self = .real(real)
    case .string(let text): self = .text(text)
    case .blob(let data): self = .blob(data)
    }
  }

  package var databaseValue: DatabaseValue {
    switch self {
    case .null: .null
    case .integer(let integer): integer.databaseValue
    case .real(let real): real.databaseValue
    case .text(let text): text.databaseValue
    case .blob(let data): data.databaseValue
    }
  }

  private enum BlobKey: String, CodingKey { case base64 }

  package init(from decoder: any Decoder) throws {
    if let blob = try? decoder.container(keyedBy: BlobKey.self) {
      let encoded = try blob.decode(String.self, forKey: .base64)
      guard let data = Data(base64Encoded: encoded) else {
        throw DecodingError.dataCorruptedError(
          forKey: .base64, in: blob, debugDescription: "not base64")
      }
      self = .blob(data)
      return
    }
    let single = try decoder.singleValueContainer()
    if single.decodeNil() {
      self = .null
    } else if let integer = try? single.decode(Int64.self) {
      self = .integer(integer)
    } else if let real = try? single.decode(Double.self) {
      self = .real(real)
    } else {
      self = .text(try single.decode(String.self))
    }
  }

  package func encode(to encoder: any Encoder) throws {
    if case .blob(let data) = self {
      var blob = encoder.container(keyedBy: BlobKey.self)
      try blob.encode(data.base64EncodedString(), forKey: .base64)
      return
    }
    var single = encoder.singleValueContainer()
    switch self {
    case .null: try single.encodeNil()
    case .integer(let integer): try single.encode(integer)
    case .real(let real): try single.encode(real)
    case .text(let text): try single.encode(text)
    case .blob: break
    }
  }
}

extension ArchiveContributor {

  /// Inserts each row's columns into `table`, as the record that produced them named them.
  ///
  /// For a contributor's `restore`, after its rows have been decoded. The column list is the
  /// row's own, which is the record's: a record writes the columns it means and nothing else.
  package static func insert(_ rows: [[String: DatabaseValue]], into table: String, db: Database)
    throws
  {
    for row in rows {
      let columns = row.keys.sorted()
      guard !columns.isEmpty else { continue }
      try db.execute(
        sql: """
          INSERT INTO \(table.quotedDatabaseIdentifier) \
          (\(columns.map(\.quotedDatabaseIdentifier).joined(separator: ", "))) \
          VALUES (\(databaseQuestionMarks(count: columns.count)))
          """,
        arguments: StatementArguments(columns.map { row[$0] ?? .null }))
    }
  }
}
