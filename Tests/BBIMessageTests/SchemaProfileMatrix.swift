//  SchemaProfileMatrix
//  The chat.db schemas the read-path suites run against, one argument each.
//
//  `SchemaProfile` is introspected, never named by release, so the matrix is a list of
//  DATABASES rather than of profiles: each entry opens a file carrying one release's tables,
//  and the profile is whatever `SchemaProfile.detect` makes of it. A suite parameterized over
//  `Profile.all` gains a release by one line here.
//
//  Two kinds of entry:
//
//  - **A committed fixture** (`CommittedChatDB`): Sonoma, Sequoia, Tahoe (26) and Golden Gate
//    (27), Apple's tables and indexes with the generator's rows. A new release's dump is made
//    on that release by `Tools/chatdb-fixtures/dump-schema.sh`; it then needs a regenerated
//    fixture (`Tools/chatdb-fixtures/generate.py`) and a `CommittedChatDB.Release` case, after
//    which it is one more line in `Profile.all`.
//  - **A release's schema dump with no fixture** (`docs/database/samples/<release>`): Big Sur
//    and Monterey, built here into a scratch file and seeded with the same corpus. Both are
//    below the deployment floor and no server runs on them. They are in the matrix because
//    every column the message serializer gates on (`IMessageRow.SchemaVariant`) is present on
//    Ventura and later, so without them the ABSENT branch is never reached through a real
//    SELECT: Big Sur lacks all five of edit, unsend, parts and quiet delivery, and Monterey
//    lacks the first three and has the last two, which is the only dumped schema that splits
//    them. The profile follows the file, not the OS, so a database older than the system
//    reading it is a schema the server must still answer for.
//
//  Monterey's dump is its `message` table alone; its other tables are Big Sur's, the release
//  before it. The serializers gate no key on a column of those tables, so the borrowed
//  definitions change no key, and `SchemaProfileWireTests` holds chats, handles and
//  attachments to the same keys on every entry.
//
//  Not in the matrix, and why:
//
//  - **Ventura (13).** Below the floor, and every column the serializer gates on is the same
//    on it as on Sonoma, so it would add run time and no branch.
//  - **High Sierra and Catalina.** Dumped, and their answer for every gated column is Big
//    Sur's, so they would add run time and no branch.
//  - **El Capitan.** Its dump has no join tables, and every chat and attachment read joins
//    them; it also predates the nanosecond dates.

import BBIMessage
import BBPersistence
import BBTestCore
import BBTestSupport
import Foundation
import GRDB

/// What every database in the matrix contains, identical across profiles so a difference in
/// a result is a difference in the SCHEMA handling rather than in the data.
enum Seeded {
  static let messages = 7
  static let chats = 3
  static let handles = 3
}

struct Profile: CustomStringConvertible, Sendable {

  enum Source: Sendable {
    /// A committed fixture, copied.
    case committed(CommittedChatDB.Release)
    /// Apple's table definitions under `docs/database/samples`, each table taken from the
    /// first of these directories that dumps it, then seeded with `SampleCorpus`.
    case samples([String])
  }

  let name: String
  /// The macOS major this release reports. `SchemaProfile.detect` uses it for one thing
  /// only (the date unit, which moved to nanoseconds at macOS 11) so it is carried
  /// alongside the schema rather than guessed from it.
  let osMajorVersion: Int
  let source: Source
  var description: String { name }

  static let all = [
    Profile(name: "big-sur", osMajorVersion: 11, source: .samples(["big-sur/Messages"])),
    Profile(
      name: "monterey", osMajorVersion: 12, source: .samples(["monterey", "big-sur/Messages"])),
    Profile(name: "sonoma", osMajorVersion: 14, source: .committed(.sonoma)),
    Profile(name: "sequoia", osMajorVersion: 15, source: .committed(.sequoia)),
    Profile(name: "tahoe", osMajorVersion: 26, source: .committed(.tahoe)),
    Profile(name: "golden-gate", osMajorVersion: 27, source: .committed(.goldenGate)),
  ]

  /// A private copy (or a fresh build) of this entry's database, opened read-only, as the
  /// server opens chat.db. Removed when the enclosing `CommittedChatDB` scope ends.
  ///
  /// - Parameter preparing: run on a writable connection to the private file before the
  ///   read-only open, for a suite that sets cells the shared corpus leaves empty. Never
  ///   reaches a committed fixture: it runs on the copy.
  func open(
    observingStatements: ReadOnlyDatabase.StatementObserver? = nil,
    preparing: (Database) throws -> Void = { _ in }
  ) throws -> ReadOnlyDatabase {
    let path: URL
    switch source {
    case .committed(let release):
      path = try CommittedChatDB.copy(release)
    case .samples:
      path = try CommittedChatDB.scratchDirectory().appendingPathComponent("chat.db")
    }
    let writer = try DatabaseQueue(path: path.path)
    try writer.write { db in
      if case .samples(let directories) = source {
        try SampleCorpus.build(in: db, from: directories)
      }
      try preparing(db)
    }
    try writer.close()
    return try ReadOnlyDatabase(path: path.path, observingStatements: observingStatements)
  }

  /// The profile the server would detect on this entry's database.
  func detect(in database: ReadOnlyDatabase) async throws -> SchemaProfile {
    try await SchemaProfile.detect(in: database, osMajorVersion: osMajorVersion)
  }
}

/// A database made from a release's schema dump, carrying the generator's corpus.
///
/// The rows are the ones `Tools/chatdb-fixtures/generate.py` seeds into every committed
/// fixture, by the same GUIDs, ROWIDs, links and dates, so a suite reads one corpus whichever
/// kind of entry it is on; only the message text, the email address and the group's name are
/// this file's own. Each insert names only the columns the release's table has, as the
/// generator does.
enum SampleCorpus {

  /// The tables every read joins across. A dump that lacks one is not an entry.
  static let tables = [
    "handle", "chat", "message", "attachment", "chat_handle_join", "chat_message_join",
    "message_attachment_join",
  ]

  /// Apple's epoch, 2001-01-01, and the generator's fixed instant, 2024-06-01 12:00 UTC.
  static let appleEpoch: TimeInterval = 978_307_200
  static let baseTime: TimeInterval = 1_717_243_200

  static func build(in db: Database, from directories: [String]) throws {
    for table in tables {
      try db.execute(sql: try definition(of: table, in: directories))
    }
    try seed(db)
  }

  /// The `CREATE TABLE` for `table` from the first directory that dumps it.
  static func definition(of table: String, in directories: [String]) throws -> String {
    for directory in directories {
      let file = Repository.url("docs/database/samples/\(directory)/\(table).sql")
      if FileManager.default.fileExists(atPath: file.path) {
        return try String(contentsOf: file, encoding: .utf8)
      }
    }
    throw SampleCorpusError.noDefinition(table: table, directories: directories)
  }

  /// Nanoseconds since Apple's epoch, `offset` seconds after the generator's fixed instant.
  static func appleTime(_ offset: TimeInterval) -> Int64 {
    Int64(baseTime - appleEpoch + offset) * 1_000_000_000
  }

  private static func seed(_ db: Database) throws {
    let handles: [(Int64, String, String?, String)] = [
      (1, "+12025550143", "US", "iMessage"),
      (2, "someone@example.com", nil, "iMessage"),
      (3, "+12025550144", "US", "SMS"),
    ]
    for (rowID, address, country, service) in handles {
      try insert(
        db, into: "handle",
        [
          "ROWID": rowID, "id": address, "country": country, "service": service,
          "uncanonicalized_id": address,
        ])
    }

    let chats: [(Int64, String, Int, String, String, String?)] = [
      (1, "iMessage;-;+12025550143", 45, "+12025550143", "iMessage", nil),
      (
        2, "iMessage;+;chat000000000000000001", 43, "chat000000000000000001", "iMessage",
        "BB test group"
      ),
      (3, "SMS;-;+12025550144", 45, "+12025550144", "SMS", nil),
    ]
    for (rowID, guid, style, identifier, service, name) in chats {
      try insert(
        db, into: "chat",
        [
          "ROWID": rowID, "guid": guid, "style": style, "chat_identifier": identifier,
          "service_name": service, "display_name": name,
        ])
    }
    for (chat, handle) in [(1, 1), (2, 1), (2, 2), (3, 3)] {
      try insert(db, into: "chat_handle_join", ["chat_id": chat, "handle_id": handle])
    }

    for message in messages {
      var cells: [String: (any DatabaseValueConvertible)?] = [
        "ROWID": message.rowID, "guid": message.guid, "text": message.text,
        "handle_id": message.handleID, "is_from_me": message.fromMe ? 1 : 0,
        "date": appleTime(message.offset), "date_read": 0, "date_delivered": 0,
        "is_delivered": 1, "is_sent": 1, "is_read": message.fromMe ? 0 : 1,
        "service": "iMessage", "type": 0, "item_type": 0,
      ]
      cells.merge(message.extra) { _, extra in extra }
      try insert(db, into: "message", cells)
      try insert(
        db, into: "chat_message_join",
        [
          "chat_id": message.chat, "message_id": message.rowID,
          "message_date": appleTime(message.offset),
        ])
    }

    try insert(
      db, into: "attachment",
      [
        "ROWID": 1, "guid": "22222222-0000-0000-0000-000000000001",
        "original_guid": "22222222-0000-0000-0000-000000000001", "created_date": appleTime(0),
        "filename": "~/Library/Messages/Attachments/ab/11/photo.heic", "uti": "public.heic",
        "mime_type": "image/heic", "transfer_name": "photo.heic", "total_bytes": 204_800,
        "is_outgoing": 0, "is_sticker": 0,
      ])
    try insert(db, into: "message_attachment_join", ["message_id": 3, "attachment_id": 1])
  }

  private struct SeedMessage {
    let rowID: Int64
    let text: String?
    let handleID: Int64
    let fromMe: Bool
    let offset: TimeInterval
    let chat: Int64
    var extra: [String: (any DatabaseValueConvertible)?] = [:]
    /// The generator's GUIDs; a ROWID here is one digit.
    var guid: String { "11111111-0000-0000-0000-00000000000\(rowID)" }
  }

  /// The generator's seven: direct and group, a photo, a tapback, a threaded reply and an
  /// edit, in its order and at its offsets.
  private static var messages: [SeedMessage] {
    [
      SeedMessage(rowID: 1, text: "BB test one", handleID: 1, fromMe: false, offset: 0, chat: 1),
      SeedMessage(rowID: 2, text: "BB test two", handleID: 0, fromMe: true, offset: 60, chat: 1),
      SeedMessage(
        rowID: 3, text: "BB test photo", handleID: 1, fromMe: false, offset: 120, chat: 1),
      SeedMessage(
        rowID: 4, text: "BB test group", handleID: 2, fromMe: false, offset: 180, chat: 2),
      SeedMessage(
        rowID: 5, text: nil, handleID: 1, fromMe: false, offset: 240, chat: 1,
        extra: [
          "associated_message_guid": "p:0/11111111-0000-0000-0000-000000000002",
          "associated_message_type": 2000,
        ]),
      SeedMessage(
        rowID: 6, text: "BB test reply", handleID: 0, fromMe: true, offset: 300, chat: 2,
        extra: [
          "thread_originator_guid": "11111111-0000-0000-0000-000000000004",
          "thread_originator_part": "0:0:0",
        ]),
      SeedMessage(
        rowID: 7, text: "BB test edited", handleID: 0, fromMe: true, offset: 360, chat: 2,
        extra: ["date_edited": appleTime(400), "part_count": 1]),
    ]
  }

  /// Inserts the cells whose columns `table` has, by name, so no value can bind to the
  /// wrong column; the rest are left out, as the generator leaves them.
  static func insert(
    _ db: Database, into table: String, _ cells: [String: (any DatabaseValueConvertible)?]
  ) throws {
    let columns = Set(try db.columns(in: table).map(\.name))
    let usable = cells.filter { columns.contains($0.key) }
    let names = usable.keys.sorted()
    try db.execute(
      sql: """
        INSERT INTO \(table) (\(names.map { "\"\($0)\"" }.joined(separator: ", ")))
        VALUES (\(names.map { ":\($0)" }.joined(separator: ", ")))
        """,
      arguments: StatementArguments(usable))
  }
}

enum SampleCorpusError: Error, CustomStringConvertible {
  case noDefinition(table: String, directories: [String])

  var description: String {
    switch self {
    case .noDefinition(let table, let directories):
      "No dump of `\(table)` in docs/database/samples/{\(directories.joined(separator: ","))}"
    }
  }
}
