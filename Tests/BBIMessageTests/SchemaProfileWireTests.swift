//  SchemaProfileWireTests
//  On every schema in the matrix, from the file to the JSON: a field whose column the schema
//  lacks is ABSENT, never null, and one whose column it has carries the cell's value.
//
//  Clients tell "this macOS cannot say" (no key) from "this message has none" (null), and
//  nothing on the server can produce the difference except the read path end to end:
//  `SchemaProfile.select` leaves the column out of the statement, the row reads it as
//  `SchemaColumn.absent`, and the serializer leaves the key out. `SchemaGatingTests` holds
//  the serializer half against hand-built rows and `SchemaColumnTests` the reading; this is
//  the three together, against Apple's tables, which no hand-built row can stand in for.
//
//  The databases are `Profile.all`. Each test case writes known cells into two of the
//  corpus's messages, on its private copy, for whichever gated columns that schema has: one
//  message with every cell set, one with every cell empty, because "present and empty" is
//  the case a plain optional collapses into "absent".
//
//  `message_processing_task` is the table the database docs name as present on Sonoma and
//  missing from the Sequoia sample. No read names it, so its absence cannot fail one; the
//  catalog test holds that for every read the server has, on every schema, by the tables
//  its statements name.

import BBCore
import BBIMessageModel
import BBPersistence
import BBSerialization
import BBTestCore
import BBTestSupport
import Foundation
import GRDB
import Testing

@testable import BBIMessage

/// A wire key whose column only some schemas have, the cells written for it, and the JSON
/// each cell must become.
struct GatedField: Sendable, CustomStringConvertible {
  let key: String
  let column: String
  /// Written on `GatedField.filledMessage`.
  let filled: DatabaseValue
  let filledWire: String
  /// Written on `GatedField.emptyMessage`: a NULL or a zero date, which a present column
  /// still reports as a present key.
  let empty: DatabaseValue
  let emptyWire: String
  var description: String { key }

  static let filledMessage = "11111111-0000-0000-0000-000000000007"
  static let emptyMessage = "11111111-0000-0000-0000-000000000001"

  /// Every field `IMessageRow.SchemaVariant` carries. A new one fails
  /// `otherKeysMatchEverySchema` on the schemas that lack its column until it is listed here.
  static let all: [GatedField] = [
    GatedField(
      key: "payloadData", column: "payload_data", filled: plist(["bb": "payload"]),
      filledWire: #"[{"bb":"payload"}]"#, empty: .null, emptyWire: "null"),
    GatedField(
      key: "messageSummaryInfo", column: "message_summary_info", filled: plist(["bb": "summary"]),
      filledWire: #"[{"bb":"summary"}]"#, empty: .null, emptyWire: "null"),
    // 2024-06-01 12:06:40 and 12:07:40 UTC, in epoch milliseconds.
    GatedField(
      key: "dateEdited", column: "date_edited",
      filled: SampleCorpus.appleTime(400).databaseValue, filledWire: "1717243600000",
      empty: 0.databaseValue, emptyWire: "null"),
    GatedField(
      key: "dateRetracted", column: "date_retracted",
      filled: SampleCorpus.appleTime(460).databaseValue, filledWire: "1717243660000",
      empty: .null, emptyWire: "null"),
    GatedField(
      key: "partCount", column: "part_count", filled: 3.databaseValue, filledWire: "3",
      empty: .null, emptyWire: "null"),
    // A NULL flag is false on the wire, not null, as `MessageSerializer` writes it.
    GatedField(
      key: "wasDeliveredQuietly", column: "was_delivered_quietly", filled: 1.databaseValue,
      filledWire: "true", empty: .null, emptyWire: "false"),
    GatedField(
      key: "didNotifyRecipient", column: "did_notify_recipient", filled: 1.databaseValue,
      filledWire: "true", empty: .null, emptyWire: "false"),
  ]

  static var keys: Set<String> { Set(all.map(\.key)) }

  private static func plist(_ dictionary: [String: String]) -> DatabaseValue {
    let data =
      (try? PropertyListSerialization.data(
        fromPropertyList: dictionary, format: .binary, options: 0)) ?? Data()
    // An encode failure leaves an empty blob, which the wire reads as null and the filled
    // expectation then fails on, naming the field.
    return data.databaseValue
  }

  /// Writes the filled and empty cells for every gated column this schema's `message` has.
  static func writeCells(_ db: Database) throws {
    let columns = Set(try db.columns(in: "message").map(\.name))
    for field in all where columns.contains(field.column) {
      for (guid, value) in [(filledMessage, field.filled), (emptyMessage, field.empty)] {
        try db.execute(
          sql: "UPDATE message SET \"\(field.column)\" = :value WHERE guid = :guid",
          arguments: ["value": value, "guid": guid])
      }
    }
  }
}

@Suite("The wire across macOS schemas", .removingChatDBCopies)
struct SchemaProfileWireTests {

  /// The JSON text of a value, as a client receives it.
  private static func wire(_ value: JSONValue) throws -> String {
    String(decoding: try value.serialize(), as: UTF8.self)
  }

  private static func repository(
    _ profile: Profile, observingStatements: ReadOnlyDatabase.StatementObserver? = nil
  ) async throws -> (ChatDatabase, SchemaProfile, Set<String>) {
    let database = try profile.open(
      observingStatements: observingStatements, preparing: GatedField.writeCells)
    let detected = try await profile.detect(in: database)
    let columns = try await database.columns(of: "message")
    return (ChatDatabase(database: database, profile: detected), detected, columns)
  }

  /// The message as the server sends it: read through the listing and through the single
  /// lookup, which are different statements, and serialized with its handle and chats.
  private static func serializedMessages(
    _ guid: String, from repository: ChatDatabase
  ) async throws -> [JSONValue] {
    let listed = try await repository.messageReads.messages(MessageQuery(limit: 100))
    let rows = [
      try #require(listed.first { $0.guid == guid }),
      try #require(try await repository.messageReads.message(guid: guid)),
    ]
    var serialized: [JSONValue] = []
    for row in rows {
      var handle: HandleRow?
      if let handleID = row.handleID {
        handle = try await repository.handleReads.handle(rowID: handleID)
      }
      let chats = try await repository.chatReads.chats(forMessageGUID: guid)
      serialized.append(
        MessageSerializer().serialize(
          row, context: .init(handle: handle, chats: chats), config: .full))
    }
    return serialized
  }

  @Test(
    "A gated key is present with the cell's value where its column is, and absent elsewhere",
    arguments: Profile.all)
  func gatedKeysFollowTheSchema(_ profile: Profile) async throws {
    let (repository, detected, columns) = try await Self.repository(profile)

    for (guid, filled) in [(GatedField.filledMessage, true), (GatedField.emptyMessage, false)] {
      for message in try await Self.serializedMessages(guid, from: repository) {
        for field in GatedField.all {
          // The profile and the file agree, so the expectation is the schema's own.
          #expect(detected.has(field.column, on: .message) == columns.contains(field.column))
          guard columns.contains(field.column) else {
            #expect(
              !message.objectKeys.contains(field.key),
              "\(profile): \(field.key) is sent, but this schema has no \(field.column)")
            continue
          }
          let value = try #require(
            message[field.key], "\(profile): \(field.key) is missing, but \(field.column) is here")
          #expect(
            try Self.wire(value) == (filled ? field.filledWire : field.emptyWire),
            "\(profile): \(field.key) on the \(filled ? "filled" : "empty") message")
        }
      }
    }
  }

  /// The gate is the seven fields and nothing else: every other key of a message, and every
  /// key of a chat, a handle and an attachment, is the same on every schema as on Sequoia's.
  /// A key that followed a column without being listed in `GatedField.all` fails here on the
  /// schemas without it.
  @Test("Every other key is the same on every schema", arguments: Profile.all)
  func otherKeysMatchEverySchema(_ profile: Profile) async throws {
    let reference = try #require(Profile.all.first { $0.name == "sequoia" })
    let (subject, _, _) = try await Self.repository(profile)
    let (newest, _, _) = try await Self.repository(reference)

    for row in try await newest.messageReads.messages(MessageQuery(limit: 100)) {
      let expected = try await Self.serializedMessages(row.guid, from: newest)
      let actual = try await Self.serializedMessages(row.guid, from: subject)
      for (theirs, ours) in zip(expected, actual) {
        #expect(
          ours.objectKeys.subtracting(GatedField.keys)
            == theirs.objectKeys.subtracting(GatedField.keys), "\(profile): message \(row.guid)")
      }
    }

    #expect(try await Self.otherKeys(subject) == Self.otherKeys(newest), "\(profile)")
  }

  /// The key sets of every chat, handle and attachment the corpus has, by kind.
  private static func otherKeys(_ repository: ChatDatabase) async throws -> [String: Set<
    Set<String>
  >] {
    let chats = try await repository.chatReads.chats(archived: .included, limit: 100)
    let participants = try await repository.chatReads.participants(
      forChatRowIDs: chats.map(\.rowID))
    let handles = try await repository.handleReads.handles(limit: 100)
    var attachments: [AttachmentRow] = []
    for message in try await repository.messageReads.messages(MessageQuery(limit: 100)) {
      attachments += try await repository.attachmentReads.attachments(forMessageGUID: message.guid)
    }
    #expect(!attachments.isEmpty, "the corpus has a photo; the attachment keys went unread")
    return [
      "chat": Set(
        chats.map {
          ChatSerializer.serialize($0, participants: .listed(participants[$0.rowID] ?? []))
            .objectKeys
        }),
      "handle": Set(handles.map { HandleSerializer.serialize($0).objectKeys }),
      "attachment": Set(
        attachments.map { AttachmentSerializer.serialize($0, hasLivePhoto: false).objectKeys }),
    ]
  }

  /// Every read the server has (`QueryPlanCatalog`), run on every schema, naming only the
  /// tables every schema has. A read of a table one release dropped, such as
  /// `message_processing_task`, fails here on every entry, including the ones that have it,
  /// so it cannot pass on a developer's Sonoma and fail on a user's Sequoia.
  @Test("Every read answers and names only the tables every schema has", arguments: Profile.all)
  func everyReadNamesSharedTables(_ profile: Profile) async throws {
    let recorder = StatementRecorder()
    let (repository, detected, _) = try await Self.repository(
      profile, observingStatements: { recorder.record($0) })
    _ = recorder.take()

    var named: [String: Set<String>] = [:]
    for read in QueryPlanCatalog.all where read.applies(to: repository) {
      try await read.read(repository)
      for statement in recorder.take() {
        for table in try Self.tables(in: statement) {
          named[table, default: []].insert(read.description)
        }
      }
    }
    #expect(!named.isEmpty, "no statement was recorded, so nothing was checked")
    let unshared = named.filter { !SampleCorpus.tables.contains($0.key) }
    #expect(unshared.isEmpty, "\(profile): reads name a table not every schema has: \(unshared)")
    #expect(Set(named.keys).isSubset(of: detected.schema.tables), "\(profile)")
  }

  /// Every table a `FROM` or `JOIN` names, less the names a `WITH` gives its own results,
  /// which are not tables of the file.
  private static func tables(in statement: String) throws -> Set<String> {
    let reference = try SourceScanner.regex(#"(?i)\b(?:FROM|JOIN)\s+"?(\w+)"?"#)
    let commonTable = try SourceScanner.regex(#"(?i)\b(\w+)\s*(?:\([^)]*\))?\s+AS\s*\("#)
    func names(_ pattern: Regex<AnyRegexOutput>) -> Set<String> {
      Set(statement.matches(of: pattern).compactMap { $0.output[1].substring }.map(String.init))
    }
    return names(reference).subtracting(names(commonTable))
  }

  /// The parameterization is only worth something while it reaches both sides of each gate:
  /// a matrix in which every schema had every column would pass every test above with the
  /// absent branch never taken. So each gated column, and `message_processing_task`, has to
  /// be present on some entry and absent from another.
  ///
  /// Except `payload_data` and `message_summary_info`, which every dump from High Sierra on
  /// carries. The only dumped schema without them is El Capitan's, which `Profile.all` leaves
  /// out (`SchemaProfileMatrix.swift` says why), so their absent branch is held by
  /// `SchemaGatingTests` on hand-built rows alone. Held here as a fact as well, so a schema
  /// that lacks one joins the matrix as a decision.
  static let onEverySchema: Set<String> = ["payload_data", "message_summary_info"]

  @Test("The matrix reaches both sides of every gate")
  func theMatrixDiscriminates() async throws {
    var columnsByProfile: [String: Set<String>] = [:]
    var tablesByProfile: [String: Set<String>] = [:]
    for profile in Profile.all {
      let database = try profile.open()
      columnsByProfile[profile.name] = try await database.columns(of: "message")
      tablesByProfile[profile.name] = try await profile.detect(in: database).schema.tables
    }
    for field in GatedField.all {
      let having = columnsByProfile.filter { $0.value.contains(field.column) }.keys
      #expect(!having.isEmpty, "no schema in the matrix has \(field.column)")
      #expect(
        (having.count == Profile.all.count) == Self.onEverySchema.contains(field.column),
        "\(field.column) is on \(having.sorted())")
    }
    let having = tablesByProfile.filter { $0.value.contains("message_processing_task") }.keys
    #expect(!having.isEmpty, "no schema in the matrix has message_processing_task")
    #expect(having.count < Profile.all.count, "every schema in the matrix has it")
  }
}
