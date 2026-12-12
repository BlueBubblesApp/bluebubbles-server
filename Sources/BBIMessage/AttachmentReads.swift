//  AttachmentReads
//  A message's attachments: one message's, one attachment by any GUID a client was told,
//  and a whole page's at once.
//
//  The bulk form answers a page in a few chunked statements rather than one per message,
//  which serialized through the single database queue and blocked every other client for
//  the duration. The section comment below has the measurement; the handle and chat halves
//  of the same page read are `HandleReads.handles(rowIDs:)` and
//  `ChatReads.chats(forMessageGUIDs:)`.

import BBCore
import BBIMessageModel
import BBPersistence
import Foundation
import GRDB

package struct AttachmentReads: ChatDatabaseReader {

  let context: ChatDatabase

  package init(_ context: ChatDatabase) { self.context = context }

  // MARK: - Attachments

  package func attachments(forMessageGUID guid: String) async throws -> [AttachmentRow] {
    let columns = profile.select(ChatDatabase.attachmentColumns, from: .attachment, alias: "a")
    let sql = """
      SELECT \(columns) FROM attachment a
      JOIN message_attachment_join maj ON maj.attachment_id = a.ROWID
      JOIN message m ON m.ROWID = maj.message_id
      WHERE m.guid = ?
      """
    let unit = dateUnit
    return try await database.read { db in
      try Row.fetchAll(db, sql: sql, arguments: [guid])
        .mapRows(in: .chatDatabase) { try AttachmentRow($0, dateUnit: unit) }
    }
  }

  /// One attachment by GUID, resolved as the reference resolves it: by `guid`, by
  /// `original_guid`, and by the trailing 36 characters of either.
  ///
  /// Messages renames an attachment after the send. A sticker's row is created under a fresh
  /// UUID, announced to clients under it, and later rewritten to `at_<n>_<message guid>` with
  /// the first value kept in `original_guid`; so is a share of ordinary attachments, incoming
  /// and outgoing. A client holds whichever GUID it was told first. `GET /attachment/:guid`
  /// and the routes under it therefore match `original_guid` as well as `guid`, each by suffix
  /// (`LIKE '%<guid>'`), and when the request is longer than a UUID try its last 36
  /// characters too, which is what lets a prefixed GUID from one device find the row another
  /// device wrote. Matching `guid` alone answered 404 to GUIDs the reference resolved, the one
  /// way a lookup breaks a shipped client. `AttachmentLookupTests` pins each form.
  ///
  /// The exact match runs first: it is the common case and the only one the index serves. The
  /// suffix forms are a table scan each and run only on a miss. `%` and `_` in the request
  /// are wildcards there, as they are in the reference. Several rows can end in the same
  /// text (every attachment of a message ends in its GUID), so the lowest ROWID wins, where
  /// the reference left the choice to the planner.
  package func attachment(guid: String) async throws -> AttachmentRow? {
    let columns = profile.select(ChatDatabase.attachmentColumns, from: .attachment, alias: "a")
    let unit = dateUnit
    let hasOriginalGUID = profile.attachmentColumns.contains("original_guid")
    let candidates =
      guid.count > Self.uuidLength ? [guid, String(guid.suffix(Self.uuidLength))] : [guid]
    return try await database.read { db in
      func first(where condition: SQL) throws -> AttachmentRow? {
        try Row.fetchOne(
          db,
          SQLRequest<Row>(
            literal:
              "SELECT \(sql: columns) FROM attachment a WHERE \(condition) ORDER BY a.ROWID LIMIT 1"
          )
        )?.mapped(in: .chatDatabase) { try AttachmentRow($0, dateUnit: unit) }
      }
      if let exact = try first(where: "a.guid = \(guid)") { return exact }
      for candidate in candidates {
        let match =
          hasOriginalGUID
          ? try first(
            where: "a.guid LIKE '%' || \(candidate) OR a.original_guid LIKE '%' || \(candidate)")
          : try first(where: "a.guid LIKE '%' || \(candidate)")
        if let match { return match }
      }
      return nil
    }
  }

  /// The length of a UUID string: where the reference cuts a longer GUID for its suffix match.
  static let uuidLength = 36

  // MARK: - Relations, in bulk
  //
  // A page of messages that asks for its relations one message at a time runs a handle
  // lookup, a chats query and an attachments query EACH, so a 1000-row page runs 3,000
  // statements -- measured at 143ms, 1.6 times the cost of fetching the rows themselves,
  // and all of it serialized through the single database queue, so it head-of-line blocks
  // every other client for the duration. Each plan is fine on its own; the COUNT is the
  // problem.
  //
  // These answer the same questions for a whole page. Chunked at `hydrationChunk`, because
  // SQLite's default parameter limit is 999 and the read routes accept a 1000-row page.

  /// Attachments by message GUID, in `a.ROWID` order — the order the per-message query
  /// already returned, verified against the real database before this replaced it.
  package func attachments(forMessageGUIDs guids: [String]) async throws -> [String:
    [AttachmentRow]]
  {
    let unit = dateUnit
    return try await context.grouped(
      guids: guids,
      columns: profile.select(ChatDatabase.attachmentColumns, from: .attachment, alias: "a"),
      from: """
        FROM attachment a
        JOIN message_attachment_join maj ON maj.attachment_id = a.ROWID
        JOIN message m ON m.ROWID = maj.message_id
        """,
      orderBy: "a.ROWID"
    ) { try AttachmentRow($0, dateUnit: unit) }
  }

}
