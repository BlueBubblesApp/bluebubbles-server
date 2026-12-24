//  AppBalloonReads
//  What an iMessage app's own messages say about it: the artwork a third-party app sent, and
//  the first turn of an app session in a chat, so a balloon this server sends looks and
//  threads like the app's own.
//
//  Its own reader because both questions decode `payload_data` archives row by row, and the
//  one consumer is the app balloon interface. `balloon_bundle_id` has no index in Apple's
//  schema, which is why each read here is bounded by a cache or by a chat seek.

import BBCore
import BBPersistence
import Foundation
import GRDB

package struct AppBalloonReads: ChatDatabaseReader {

  let context: ChatDatabase

  package init(_ context: ChatDatabase) { self.context = context }

  /// The balloon artwork an app sent us, for re-use on a message we send as that app.
  ///
  /// A Mac generally does not have a third-party iMessage app installed: Game Pigeon ships
  /// iOS-only, so there is no local icon to read, and a balloon we send draws without one.
  /// The app's own artwork IS present, though, in the `ai` key of any message that app sent
  /// to this Mac. This finds the most recent one.
  ///
  /// Nil when this Mac has never received a message from that app, which is the honest
  /// answer: there is nowhere else the icon could come from.
  ///
  /// CACHED, because this is not one indexed lookup on a send: `balloon_bundle_id` has no index in
  /// Apple's schema, and adding one to chat.db is not something this server may do, so the plan is
  /// `SCAN m` over every row -- a full read of the table when nothing matches, which is the COMMON
  /// case, since most Macs have never received a message from a third-party iMessage app. That
  /// cost was paid on every send as that app.
  ///
  /// Invalidation is answered by a TTL rather than by a token: an app's own artwork does not change, and chat.db commits constantly on an
  /// active Mac -- our own sends commit -- so a commit-counter key would miss precisely when
  /// it is wanted. An hour-old icon is the same icon.
  package func balloonIcon(bundleID: String) async throws -> Data? {
    if let cached = context.balloonIcons.withLock({ $0[bundleID] }) { return cached }
    let icon = try await loadBalloonIcon(bundleID: bundleID)
    context.balloonIcons.withLock { $0[bundleID] = icon }
    return icon
  }

  private func loadBalloonIcon(bundleID: String) async throws -> Data? {
    try await database.read { db in
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT m.payload_data AS payload FROM message m
          WHERE m.is_from_me = 0 AND m.balloon_bundle_id = ? AND m.payload_data IS NOT NULL
          ORDER BY m.ROWID DESC LIMIT 5
          """,
        arguments: [bundleID]
      )
      for row in rows.mapRows(in: .chatDatabase, { $0 }) {
        guard let payload = row.optional("payload") as Data?,
          let icon = AppMessagePayload.icon(in: payload)
        else { continue }
        return icon
      }
      return nil
    }
  }

  /// The first message of an app session in a chat, so a later turn can be sent as an update
  /// to it rather than as a balloon of its own.
  ///
  /// Messages threads an iMessage app's turns through the association columns: every turn
  /// after the first carries `associated_message_type` 2 and the FIRST turn's GUID, and the
  /// turn it supersedes is rewritten to 3 when it lands (the first pointing at itself, a later
  /// one keeping its pointer to the first). MEASURED
  /// across every Game Pigeon game and every poll with more than one turn: the pointer is
  /// always to the first turn, never the previous one (a poll's fourth vote names the poll).
  /// A turn this server sends has to name the same message, and nothing in the row names a
  /// session but the archive's `sessionIdentifier`, which is why this decodes payloads: the
  /// newest 200 balloons of this app in this chat, bounded by how many games one conversation
  /// holds rather than by `chat.db`. `balloon_bundle_id` has no index and `chat_message_join`
  /// does, so the chat is the seek and the bundle id the filter.
  ///
  /// The answer is what the thread already names where it names anything (a first turn
  /// deleted locally is still what the other turns point at), else the earliest turn. Nil
  /// when nothing in the chat carries the session: that is a first turn, and it goes
  /// unlinked.
  package func appSessionOrigin(
    chatGUID: String, bundleID: String, sessionID: UUID
  ) async throws -> String? {
    guard let chats = await context.chatRowIDs(for: chatGUID), !chats.isEmpty else { return nil }
    let sql: SQL = """
      SELECT m.guid AS guid, m.associated_message_type AS association,
             m.associated_message_guid AS origin, m.payload_data AS payload
      FROM message m
      JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
      WHERE cmj.chat_id IN (\(SQL.list(chats))) AND m.balloon_bundle_id = \(bundleID)
        AND m.payload_data IS NOT NULL
      ORDER BY m.date DESC LIMIT 200
      """
    let wanted = sessionID.uuidString.uppercased()
    return try await database.read { db in
      let rows = try Row.fetchAll(db, SQLRequest<Row>(literal: sql))
      // Newest first, so the LAST match is the earliest turn.
      var earliest: (guid: String, association: Int, origin: String?)?
      for row in rows.mapRows(in: .chatDatabase, { $0 }) {
        guard let payload = row.optional("payload") as Data?,
          let session = AppMessagePayload.envelope(from: payload)?.sessionID,
          session.uppercased() == wanted,
          let guid = row.optional("guid") as String?
        else { continue }
        earliest = (guid, row.optional("association") ?? 0, row.optional("origin"))
      }
      guard let earliest else { return nil }
      if [2, 3].contains(earliest.association), let origin = earliest.origin, !origin.isEmpty {
        return origin
      }
      return earliest.guid
    }
  }
}
