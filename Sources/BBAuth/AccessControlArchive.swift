//  AccessControlArchive
//  The access-control section of a server export, read and written by the module that owns it.
//
//  The blocklist and the allowlist, as `BlockedClient` and `AllowedClient` records: an export
//  reads them through `AccessControlStore`, and a restore decodes every row into one before
//  anything is written, so a hand-edited row refuses the section with both lists as they were.
//  A RUNNING server is not restored through `restore(_:into:)` at all, because its
//  `AccessControlService` is the authority and rewrites the tables from memory on its next
//  change; the importer hands it `lists(from:)` instead.
//
//  The section file keeps its format: `{"allowed": [...], "blocked": [...]}`, each row its
//  columns by name. See `ArchiveContributor`.

import BBPersistence
import Foundation
import GRDB

package enum AccessControlArchive: ArchiveContributor {

  package static let schema: any SchemaContributor.Type = AccessControlSchema.self

  package static let archivedTables = ["blocked_client", "allowed_client"]

  package static let unarchivedTables: [String: String] = [
    "auth_failure":
      "The recent-failure ring is what happened to THIS server; restored onto another it would "
      + "show failures that never reached it.",
    "paired_client":
      "A token-auth pairing is a credential this server issued to one client. No section "
      + "carries one, and the client pairs again with the server it is moved to.",
  ]

  /// The section file's two keys.
  static let blockedKey = "blocked"
  static let allowedKey = "allowed"

  /// Both lists, decoded.
  package struct Lists: Sendable {
    package let blocked: [BlockedClient]
    package let allowlist: [AllowedClient]

    package var count: Int { blocked.count + allowlist.count }
  }

  package static func archive(from db: Database) throws -> [String: [ArchivedRow]] {
    let (blocked, allowlist) = try AccessControlStore.lists(in: db)
    return [
      allowedKey: allowlist.map { ArchivedRow($0.columns) },
      blockedKey: blocked.map { ArchivedRow($0.columns) },
    ]
  }

  /// An archive's rows as records, for handing to a running server's controller. Throws on a
  /// row this version cannot read.
  package static func lists(from archive: [String: [ArchivedRow]]) throws -> Lists {
    Lists(
      blocked: try (archive[blockedKey] ?? []).map { try BlockedClient(row: $0.row) },
      allowlist: try (archive[allowedKey] ?? []).map { try AllowedClient(row: $0.row) })
  }

  /// For a server that is not running; see the header.
  package static func restore(_ archive: [String: [ArchivedRow]], into db: Database) throws -> Int {
    let lists = try lists(from: archive)
    try AccessControlStore.write(blocked: lists.blocked, db: db)
    try AccessControlStore.write(allowlist: lists.allowlist, db: db)
    return lists.count
  }

  package static func recordCount(in archive: [String: [ArchivedRow]]) -> Int {
    (archive[blockedKey]?.count ?? 0) + (archive[allowedKey]?.count ?? 0)
  }
}
