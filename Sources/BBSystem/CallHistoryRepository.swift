//  CallHistoryRepository
//  Read-only access to the macOS call log, for the FaceTime recents API.
//
//  WHY A DATABASE AND NOT THE PRIVATE API. `TUCallCenter` exposes the calls happening NOW and
//  keeps no history: there is no "recent calls" selector on it (checked against the dumped
//  headers). The log lives in a Core Data store that FaceTime and Phone both write:
//
//      ~/Library/Application Support/CallHistoryDB/CallHistory.storedata
//
//  Reading it directly means recents work with NO helper injected and no SIP changes: this
//  is the one FaceTime feature that needs neither. It needs Full Disk Access, which the
//  server already has for chat.db.
//
//  The same rules as chat.db apply, for the same reason: never SELECT *, never assume a
//  column exists, and read every cell through `MappedRow`, never `row["x"]`, whose `try!`
//  ends the process on a cell that does not hold its column's type. Apple owns this schema.
//
//  THE JOIN TABLE NAME IS NOT A CONSTANT. Core Data names its many-to-many tables after
//  internal ENTITY NUMBERS: one build has `Z_2REMOTEPARTICIPANTHANDLES` with columns
//  `Z_2REMOTEPARTICIPANTCALLS` / `Z_4REMOTEPARTICIPANTHANDLES`. Those digits are assigned by
//  the model compiler and shift when Apple adds an entity, so hardcoding them would silently
//  return zero participants on some other macOS build. They are discovered at runtime instead.

import BBCore
import BBPersistence
import Foundation
import GRDB

// MARK: - Model

/// One entry in the call log, narrowed to what a client would show in a recents list.
///
/// `ZCALLRECORD` carries junk-confidence scores, carrier identifiers, emergency-call and
/// screen-sharing flags, blocking-extension names and a trust score. None of that belongs in
/// a recents list, and some of it is a privacy hazard to hand out, so it is not exposed.
package struct CallRecord: Sendable, Equatable, Codable {
  /// FaceTime's own identifier for the call, stable across reads.
  package let id: String
  /// The other party, as dialed or received. Nil on a record Apple stored without one.
  package let address: String?
  /// The name macOS resolved at the time of the call.
  package let displayName: String?
  package let date: Date
  package let duration: TimeInterval
  package let isOutgoing: Bool
  package let isAnswered: Bool
  /// Video vs audio. FaceTime video is call type 8; audio is 16.
  package let isVideo: Bool
  /// `com.apple.FaceTime` for FaceTime; carrier calls report their own provider.
  package let service: String?
  /// Set when the call was a group conversation.
  package let groupUUID: String?
  /// Everyone on the far side. A 1:1 call has one; a group call has several.
  package let participants: [String]

  /// Incoming and never answered: what a client badges as missed. Derived rather than
  /// stored, because the database has no "missed" column: it records direction and answer
  /// separately, and an unanswered OUTGOING call is not a missed call.
  package var isMissed: Bool { !isOutgoing && !isAnswered }

  package init(
    id: String, address: String?, displayName: String?, date: Date,
    duration: TimeInterval, isOutgoing: Bool, isAnswered: Bool, isVideo: Bool,
    service: String?, groupUUID: String?, participants: [String]
  ) {
    self.id = id
    self.address = address
    self.displayName = displayName
    self.date = date
    self.duration = duration
    self.isOutgoing = isOutgoing
    self.isAnswered = isAnswered
    self.isVideo = isVideo
    self.service = service
    self.groupUUID = groupUUID
    self.participants = participants
  }
}

// MARK: - Repository

extension RowSource {
  /// The macOS call log. Records are read with their `Z_PK`, which is the key a bad cell is
  /// logged with; a participant row carries none.
  static let callHistory = RowSource(
    file: "CallHistory.storedata", summary: "the call history", keyColumn: "Z_PK")
}

package struct CallHistoryRepository: Sendable {

  /// The service provider FaceTime writes. Phone calls carry a carrier identifier instead.
  package static let faceTimeService = "com.apple.FaceTime"

  private let database: ReadOnlyDatabase
  private let schema: Schema

  package static var defaultPath: String {
    ApplicationSupport.realHomeDirectory
      + "/Library/Application Support/CallHistoryDB/CallHistory.storedata"
  }

  /// Opens the log, or returns nil when this Mac has none.
  ///
  /// A missing store is NOT an error: a machine that has never placed a FaceTime or phone
  /// call has no `CallHistoryDB` at all, and the honest answer for that is an empty list
  /// rather than a 500 telling the user something is broken.
  package init?(path: String = CallHistoryRepository.defaultPath) async throws {
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    let database = try ReadOnlyDatabase(path: path)
    guard let schema = try await Schema(database: database) else { return nil }
    self.database = database
    self.schema = schema
  }

  // MARK: - Schema discovery

  /// What THIS machine's store actually contains, read through `IntrospectedSchema` like
  /// every other database of Apple's.
  struct Schema: Sendable {
    static let calls = "ZCALLRECORD"

    let introspected: IntrospectedSchema
    /// Nil when the many-to-many table is absent or unrecognized: participants are then
    /// reported as just the record's own address rather than failing the whole query.
    let participantJoin: ParticipantJoin?

    struct ParticipantJoin: Sendable {
      let table: String
      let callColumn: String
      let handleColumn: String
    }

    /// Core Data numbers the join table by entity id, so it is matched on shape, not on a
    /// literal.
    static func isParticipantJoin(_ table: String) -> Bool {
      table.hasPrefix("Z_") && table.hasSuffix("REMOTEPARTICIPANTHANDLES")
    }

    init?(database: ReadOnlyDatabase) async throws {
      let introspected = try await IntrospectedSchema.detect(in: database) {
        $0 == Self.calls || Self.isParticipantJoin($0)
      }
      guard introspected.tables.contains(Self.calls) else { return nil }
      self.introspected = introspected

      guard introspected.tables.contains("ZHANDLE"),
        let table = introspected.tables.sorted().first(where: Self.isParticipantJoin)
      else {
        self.participantJoin = nil
        return
      }
      let columns = introspected.columns(of: table)
      guard let callColumn = columns.first(where: { $0.hasSuffix("CALLS") }),
        let handleColumn = columns.first(where: { $0.hasSuffix("HANDLES") })
      else {
        self.participantJoin = nil
        return
      }
      self.participantJoin = ParticipantJoin(
        table: table, callColumn: callColumn, handleColumn: handleColumn
      )
    }

    /// Whether the call table carries `column`.
    func callsHave(_ column: String) -> Bool {
      introspected.has(column, on: Self.calls)
    }
  }

  // MARK: - Reads

  /// The most recent calls, newest first.
  ///
  /// Ordered by `ZDATE DESC`, which is the one index Apple ships on this table
  /// (`Z_CallRecord_byDateIndex`) so the page is an index scan rather than a sort of the
  /// entire log.
  package func recents(
    limit: Int = 50,
    offset: Int = 0,
    services: CallServices = .faceTimeOnly
  ) async throws -> [CallRecord] {
    // The columns this store carries, quoted; a schema change drops a FIELD rather than
    // taking the whole query down.
    let (columns, _) = schema.introspected.select(
      [
        "Z_PK", "ZUNIQUE_ID", "ZADDRESS", "ZNAME", "ZDATE", "ZDURATION",
        "ZORIGINATED", "ZANSWERED", "ZCALLTYPE", "ZSERVICE_PROVIDER",
        "ZPARTICIPANTGROUPUUID",
      ], from: Schema.calls)
    guard schema.callsHave("ZDATE") else { return [] }

    // `Row` is not Sendable, so every row is mapped to a value type INSIDE the read
    // block; only Sendable data crosses back out.
    let filterService =
      (services == .faceTimeOnly && schema.callsHave("ZSERVICE_PROVIDER"))
      ? Self.faceTimeService : nil
    let sql =
      "SELECT \(columns) FROM ZCALLRECORD"
      + (filterService != nil ? " WHERE ZSERVICE_PROVIDER = ?" : "")
      + " ORDER BY ZDATE DESC LIMIT ? OFFSET ?"
    let page = max(0, limit)
    let skip = max(0, offset)

    let raw: [RawRecord] = try await database.read { db in
      var arguments: [any DatabaseValueConvertible] = []
      if let filterService { arguments.append(filterService) }
      arguments.append(page)
      arguments.append(skip)
      return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
        .mapRows(in: .callHistory, RawRecord.init(row:))
        .compactMap { $0 }
    }

    // Participants in ONE query for the whole page. Per-record lookups would make a
    // 50-call page 51 queries against a database another process is writing.
    let participants = try await participantsByCall(callKeys: raw.compactMap(\.key))
    return raw.map { $0.record(participants: participants) }
  }

  /// A row, decoded into something that can leave the database's isolation.
  private struct RawRecord: Sendable {
    let key: Int64?
    let uniqueID: String?
    let address: String?
    let displayName: String?
    let date: Double
    let duration: Double
    let originated: Bool
    let answered: Bool
    let callType: Int?
    let service: String?
    let groupUUID: String?

    /// Nil for a record with no date, which the page leaves out. A cell that will not
    /// convert reads as NULL, so a mistyped date drops its record rather than the page.
    init?(row: MappedRow) {
      guard let date: Double = row.optional("ZDATE") else { return nil }
      self.date = date
      self.key = row.optional("Z_PK")
      self.uniqueID = (row.optional("ZUNIQUE_ID") as String?).flatMap { $0.isEmpty ? nil : $0 }
      self.address = (row.optional("ZADDRESS") as String?).flatMap { $0.isEmpty ? nil : $0 }
      self.displayName = (row.optional("ZNAME") as String?).flatMap { $0.isEmpty ? nil : $0 }
      self.duration = row.optional("ZDURATION") ?? 0
      self.originated = (row.optional("ZORIGINATED") as Int?) == 1
      self.answered = (row.optional("ZANSWERED") as Int?) == 1
      self.callType = row.optional("ZCALLTYPE")
      self.service = row.optional("ZSERVICE_PROVIDER")
      self.groupUUID = (row.optional("ZPARTICIPANTGROUPUUID") as Data?)
        .flatMap(CallHistoryRepository.uuidString(from:))
    }

    func record(participants: [Int64: [String]]) -> CallRecord {
      let joined = key.flatMap { participants[$0] } ?? []
      return CallRecord(
        // Fall back to the row key so every record has a stable id even if Apple ever
        // stops populating ZUNIQUE_ID: a client de-duplicating on id must never see
        // two distinct calls collapse into one.
        id: uniqueID ?? "callrecord-\(key.map(String.init) ?? UUID().uuidString)",
        address: address,
        displayName: displayName,
        // Core Data counts seconds from Apple's 2001 epoch, fractional, so this is the
        // `.seconds` unit without the whole-second truncation an `AppleTimestamp`'s integer value would apply.
        date: Date(timeIntervalSince1970: date + appleEpochOffset),
        duration: duration,
        isOutgoing: originated,
        isAnswered: answered,
        isVideo: callType == 8,
        service: service,
        groupUUID: groupUUID,
        // A 1:1 call has no join rows on some builds, so fall back to the address
        // rather than reporting a call with nobody on it.
        participants: joined.isEmpty ? [address].compactMap { $0 } : joined
      )
    }
  }

  private func participantsByCall(callKeys: [Int64]) async throws -> [Int64: [String]] {
    guard let join = schema.participantJoin, !callKeys.isEmpty else { return [:] }
    return try await database.read { db in
      var result: [Int64: [String]] = [:]
      let table = Self.quoteIdentifier(join.table)
      let callColumn = Self.quoteIdentifier(join.callColumn)
      let handleColumn = Self.quoteIdentifier(join.handleColumn)
      for batch in callKeys.chunked(into: 500) {
        let placeholders = SQLPlaceholders.list(batch.count)
        let sql = """
          SELECT j.\(callColumn) AS call_key, h.ZVALUE AS value
          FROM \(table) j
          JOIN ZHANDLE h ON h.Z_PK = j.\(handleColumn)
          WHERE j.\(callColumn) IN (\(placeholders))
          """
        let pairs = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(batch))
          .mapRows(in: .callHistory) {
            (key: $0.optional("call_key") as Int64?, value: $0.optional("value") as String?)
          }
        for pair in pairs {
          guard let key = pair.key, let value = pair.value, !value.isEmpty else { continue }
          result[key, default: []].append(value)
        }
      }
      return result
    }
  }

  /// Core Data stores a UUID as a raw 16-byte blob, not as text.
  static func uuidString(from data: Data) -> String? {
    guard data.count == 16 else { return nil }
    return UUID(uuid: data.withUnsafeBytes { $0.load(as: uuid_t.self) }).uuidString
  }

  private static func quoteIdentifier(_ identifier: String) -> String {
    "\"\(identifier.replacingOccurrences(of: "\"", with: "\"\""))\""
  }
}

/// Which calls `CallHistoryRepository.recents` lists: FaceTime's, or every provider's.
package enum CallServices: Sendable, Equatable {
  case faceTimeOnly
  case all
}
