//  ContactsArchive
//  The contacts section of a server export, read and written by the module that owns it.
//
//  Three tables travel together: the contact, its addresses (the contact row alone is a name;
//  every phone number and email is in `contact_address`) and whether it is switched off. Each
//  row is decoded into a record before anything is written, and the decode is where an
//  archive is held to what a contact must be: a row with no `id`, or with a value of the wrong
//  kind, refuses the section with the index as it was. Written column by column, such a row
//  would land, and the next listing would end the process on it.
//
//  The columns a contact row carries are `ContactIndex.contactWriteColumns`, the one list the
//  index writes with, so the archive and the index cannot disagree about what a contact is.
//  See `ArchiveContributor` for the format, which is unchanged.

import BBPersistence
import Foundation
import GRDB

package enum ContactsArchive: ArchiveContributor {

  package static let schema: any SchemaContributor.Type = ContactsSchema.self

  /// The contact table first: its rows are what the section counts, and it is written first
  /// on the way back in because the other two refer to it.
  package static let archivedTables = [Contact.table, Address.table, Disabled.table]

  package static let unarchivedTables: [String: String] = [:]

  package static func archive(from db: Database) throws -> [String: [ArchivedRow]] {
    [
      Contact.table: try Contact.all(in: db).map { ArchivedRow($0.columns) },
      Address.table: try Address.all(in: db).map { ArchivedRow($0.columns) },
      Disabled.table: try Disabled.all(in: db).map { ArchivedRow($0.columns) },
    ]
  }

  package static func restore(_ archive: [String: [ArchivedRow]], into db: Database) throws -> Int {
    // Decoded first, all of it: a row that cannot be read refuses before the DELETE.
    let contacts = try (archive[Contact.table] ?? []).map { try Contact(row: $0.row) }
    let addresses = try (archive[Address.table] ?? []).map { try Address(row: $0.row) }
    let disabled = try (archive[Disabled.table] ?? []).map { try Disabled(row: $0.row) }

    // In reverse for the delete and in order for the insert: the other two refer to the first.
    for table in archivedTables.reversed() {
      try db.execute(sql: "DELETE FROM \(table)")
    }
    try insert(contacts.map(\.columns), into: Contact.table, db: db)
    try insert(addresses.map(\.columns), into: Address.table, db: db)
    try insert(disabled.map(\.columns), into: Disabled.table, db: db)
    return contacts.count
  }

  /// Contacts, not rows: a contact's addresses travel beside it and are not more contacts.
  package static func recordCount(in archive: [String: [ArchivedRow]]) -> Int {
    archive[Contact.table]?.count ?? 0
  }

  // MARK: - Records

  /// One `contact` row, every column `ContactIndex` writes.
  struct Contact: Equatable {
    static let table = "contact"

    let id: String
    let source: Int
    let firstName, lastName, displayName, nickname, birthday, externalID: String?
    let accountKind, accountName, searchHaystack, contentHash: String?
    let hasAvatar: Bool
    let avatarHash: String?
    let updatedAt: Date

    /// Decoded, never read through the subscript, which traps on a value of the wrong kind.
    /// `has_avatar` takes the schema's default when a row does not carry it, as an `INSERT`
    /// naming only the other columns would: an archive from before the column has none.
    init(row: Row) throws {
      id = try row.decode(String.self, forColumn: "id")
      source = try row.decode(Int.self, forColumn: "source")
      firstName = try row.decode(String?.self, forColumn: "first_name")
      lastName = try row.decode(String?.self, forColumn: "last_name")
      displayName = try row.decode(String?.self, forColumn: "display_name")
      nickname = try row.decode(String?.self, forColumn: "nickname")
      birthday = try row.decode(String?.self, forColumn: "birthday")
      externalID = try row.decode(String?.self, forColumn: "external_id")
      accountKind = try row.decode(String?.self, forColumn: "account_kind")
      accountName = try row.decode(String?.self, forColumn: "account_name")
      searchHaystack = try row.decode(String?.self, forColumn: "search_haystack")
      contentHash = try row.decode(String?.self, forColumn: "content_hash")
      hasAvatar = try row.decode(Bool?.self, forColumn: "has_avatar") ?? false
      avatarHash = try row.decode(String?.self, forColumn: "avatar_hash")
      updatedAt = try row.decode(Date.self, forColumn: "updated_at")
    }

    /// Keyed by `ContactIndex.contactWriteColumns`; `ContactsArchiveTests` holds the two equal.
    var columns: [String: DatabaseValue] {
      [
        "id": id.databaseValue, "source": source.databaseValue,
        "first_name": firstName.databaseValue, "last_name": lastName.databaseValue,
        "display_name": displayName.databaseValue, "nickname": nickname.databaseValue,
        "birthday": birthday.databaseValue, "external_id": externalID.databaseValue,
        "account_kind": accountKind.databaseValue, "account_name": accountName.databaseValue,
        "search_haystack": searchHaystack.databaseValue,
        "content_hash": contentHash.databaseValue, "has_avatar": hasAvatar.databaseValue,
        "avatar_hash": avatarHash.databaseValue, "updated_at": updatedAt.databaseValue,
      ]
    }

    static func all(in db: Database) throws -> [Contact] {
      try Row.fetchAll(
        db,
        sql: "SELECT \(ContactIndex.contactWriteColumnList) FROM contact ORDER BY rowid"
      ).map(Contact.init(row:))
    }
  }

  /// One `contact_address` row.
  struct Address: Equatable {
    static let table = "contact_address"

    let normalized: String
    let reversed: String
    let kind: Int
    let contactID: String
    let raw: String?

    init(row: Row) throws {
      normalized = try row.decode(String.self, forColumn: "normalized")
      reversed = try row.decode(String.self, forColumn: "reversed")
      kind = try row.decode(Int.self, forColumn: "kind")
      contactID = try row.decode(String.self, forColumn: "contact_id")
      raw = try row.decode(String?.self, forColumn: "raw")
    }

    /// Keyed by `ContactIndex.addressWriteColumns`.
    var columns: [String: DatabaseValue] {
      [
        "normalized": normalized.databaseValue, "reversed": reversed.databaseValue,
        "kind": kind.databaseValue, "contact_id": contactID.databaseValue,
        "raw": raw.databaseValue,
      ]
    }

    static func all(in db: Database) throws -> [Address] {
      try Row.fetchAll(
        db,
        sql: "SELECT \(ContactIndex.addressWriteColumnList) FROM contact_address ORDER BY rowid"
      ).map(Address.init(row:))
    }
  }

  /// One `contact_disabled` row: a contact the person switched off.
  struct Disabled: Equatable {
    static let table = "contact_disabled"
    static let columnNames = ["contact_id", "disabled_at"]

    let contactID: String
    let disabledAt: Date

    init(row: Row) throws {
      contactID = try row.decode(String.self, forColumn: "contact_id")
      disabledAt = try row.decode(Date.self, forColumn: "disabled_at")
    }

    var columns: [String: DatabaseValue] {
      ["contact_id": contactID.databaseValue, "disabled_at": disabledAt.databaseValue]
    }

    static func all(in db: Database) throws -> [Disabled] {
      try Row.fetchAll(
        db, sql: "SELECT contact_id, disabled_at FROM contact_disabled ORDER BY rowid"
      ).map(Disabled.init(row:))
    }
  }
}
