//  ArchivedTable
//  A section of a server export that holds one table as a JSON array of the owner's archive
//  rows.
//
//  **An archive row is not the storage record.** The record's coding keys are its columns,
//  so a section written by encoding the record changes format whenever a migration renames a
//  column, and a backup written before the rename stops importing with nothing failing until
//  somebody needs it. An `ArchiveRow` declares the archive's own keys, and its owner maps it
//  to and from the record: a rename changes that mapping, never the file.
//
//  The section is the rows in the owner's order, each object's keys sorted, a nil value left
//  out, dates in ISO 8601 and bytes in base64: what the exporter's encoder writes. Every row
//  is decoded before the first write, inside the caller's transaction, so a row this version
//  cannot read throws with the table as it was.

import Foundation
import GRDB

/// One row of an `ArchivedTable`, in the archive's own keys.
///
/// `ArchiveKeys` lists every key the row can write. It is what a test holds to the format
/// version: a key added, removed or respelled is a format change.
package protocol ArchiveRow: Codable, Sendable {
  associatedtype ArchiveKeys: CodingKey & CaseIterable
}

/// One table carried by a section, read and written by the module that owns it.
package struct ArchivedTable: Sendable {

  /// The table the rows come from and go back into.
  package let table: String
  /// Every key a row of this section can carry, sorted. See `ArchiveRow`.
  package let keys: [String]

  private let exportRows: @Sendable (Database, JSONEncoder) throws -> (Data, Int)
  private let prepareRows:
    @Sendable (Data, JSONDecoder) throws -> @Sendable (Database) throws -> Int

  /// - Parameter read: every row of `table`, in the order the section lists them.
  /// - Parameter replace: writes `rows` over everything in `table`. Called with every row
  ///   already decoded.
  package init<Row: ArchiveRow>(
    table: String, rows _: Row.Type,
    read: @escaping @Sendable (Database) throws -> [Row],
    replace: @escaping @Sendable ([Row], Database) throws -> Void
  ) {
    self.table = table
    self.keys = Row.ArchiveKeys.allCases.map(\.stringValue).sorted()
    self.exportRows = { db, encoder in
      let rows = try read(db)
      return (try encoder.encode(rows), rows.count)
    }
    self.prepareRows = { data, decoder in
      let rows = try decoder.decode([Row].self, from: data)
      return { db in
        try replace(rows, db)
        return rows.count
      }
    }
  }

  /// The section's file, and how many rows it holds.
  package func export(from db: Database, encoder: JSONEncoder) throws -> (Data, Int) {
    try exportRows(db, encoder)
  }

  /// Decodes and validates every row before any write opens, returning the closure that
  /// replaces the table inside the caller's transaction.
  package func prepare(
    _ data: Data, decoder: JSONDecoder
  ) throws -> @Sendable (Database) throws -> Int {
    try prepareRows(data, decoder)
  }

  /// Replaces the table with the section's rows, inside the caller's transaction, and
  /// returns how many it wrote.
  package func restore(_ data: Data, decoder: JSONDecoder, into db: Database) throws -> Int {
    try prepare(data, decoder: decoder)(db)
  }
}
