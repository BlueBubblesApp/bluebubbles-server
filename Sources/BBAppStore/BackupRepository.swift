//  BackupRepository
//  The only path to the `backup` table.
//
//  A repository even though the table has one caller, because the rule is worth being able
//  to state without exceptions: every table in the app database is owned by a repository in
//  this folder, and a table's statements are not somewhere else because that is where they
//  happened to be written first.

import BBCore
import BBPersistence
import Foundation
import GRDB

/// An opaque client blob. The server stores and returns these and never parses them, which
/// is what keeps a client-side format change from needing a server release.
package struct Backup: Sendable, Codable, FetchableRecord, PersistableRecord {
  package static let databaseTableName = "backup"

  package var id: Int64?
  package var kind: String
  package var name: String
  package var payload: Data
  package var createdAt: Date

  enum CodingKeys: String, CodingKey {
    case id, kind, name, payload
    case createdAt = "created_at"
  }

  package init(id: Int64?, kind: String, name: String, payload: Data, createdAt: Date) {
    self.id = id
    self.kind = kind
    self.name = name
    self.payload = payload
    self.createdAt = createdAt
  }

  /// The document as it is stored: `name` written into an object that lacks one, as the v1
  /// contract does, so a listing can be told apart without the client having put the name
  /// in twice. A document that already names itself keeps its own value, and one that is
  /// not an object is stored as it came.
  package static func document(_ document: JSONValue, named name: String) -> JSONValue {
    guard case .object(var fields) = document, fields["name"] == nil else { return document }
    fields["name"] = .string(name)
    return .object(fields)
  }
}

package struct BackupRepository: Sendable {

  private let database: AppDatabase

  package init(database: AppDatabase) {
    self.database = database
  }

  package func all(kind: String) async throws -> [Backup] {
    try await database.read { db in
      try Backup.filter(Column("kind") == kind).order(Column("name")).fetchAll(db)
    }
  }

  /// Stores a backup, replacing any of the same kind and name.
  package func save(kind: String, name: String, payload: Data) async throws {
    try await database.write { db in
      // `let`: Backup is a PersistableRecord, so `save` is non-mutating and there is no
      // generated id written back into the value.
      let record = Backup(
        id: try Backup
          .filter(Column("kind") == kind && Column("name") == name)
          .fetchOne(db)?.id,
        kind: kind,
        name: name,
        payload: payload,
        createdAt: Date()
      )
      try record.save(db)
    }
  }

  /// Deletes one backup by name, or every backup of a kind when `name` is nil.
  ///
  /// - Returns: how many rows were removed.
  @discardableResult
  package func delete(kind: String, name: String?) async throws -> Int {
    try await database.write { db in
      var request = Backup.filter(Column("kind") == kind)
      if let name { request = request.filter(Column("name") == name) }
      return try request.deleteAll(db)
    }
  }
}
