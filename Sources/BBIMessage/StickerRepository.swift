//  StickerRepository
//  Read-only access to this Mac's sticker store.
//
//  The store is `stickers.stickerdb` in the `com.apple.stickersd.group` container: a Core
//  Data + CloudKit database owned by `stickersd`, holding two tables worth reading:
//
//    ZMANAGEDSTICKER          one row per sticker, with its identity, origin and dates
//    ZMANAGEDREPRESENTATION   one row per rendition, INCLUDING the image bytes in ZDATA
//
//  So the bytes are right there, and reading needs no Private API at all: listing and
//  downloading stickers works on a Mac with no helper, which is why this is a repository
//  next to `ChatDatabase` rather than another helper call. WRITING does need the
//  helper: the container is entitled to the app group and this server is not. See
//  `IMStickerStore` in the helper, and `docs/STICKER_LIBRARY.md`.
//
//  The same rules as chat.db hold, for the same reasons: never SELECT *, never widen a
//  query to avoid a join, and read every cell through `MappedRow`, never `row["x"]`, whose
//  `try!` ends the process on a cell that does not hold its column's type. Apple owns this
//  schema too, and `stickers.stickerdb` is newer than chat.db (it did not exist before
//  Sonoma) so a column here is if anything more likely to move.

import BBCore
import BBPersistence
import Foundation
import GRDB
import ImageIO

/// Which shelf of the store a sticker sits on.
///
/// `ZMANAGEDSTICKER.ZTYPE`, and the mapping was read off the store rather than guessed. The
/// giveaway is a sticker that is on BOTH shelves: this Mac holds one custom Live Sticker,
/// and the store has two rows for it: a `ZTYPE = 1` row whose own identifier is
/// `AC20781C-…`, and a `ZTYPE = 0` row with a fresh identifier whose `ZEXTERNALURI` is
/// `sticker:///user/identifier/AC20781C-…`, pointing back at the first.
///
/// A donation to recents is exactly that shape: `donateStickerToRecents…` takes a NEW
/// identifier and an external URI naming the source, so `0` is the recent and `1` is the
/// saved original. It holds for the rest of the store too: the emoji and Memoji rows are all
/// `ZTYPE = 0` with `sticker:///emoji/…` and `sticker:///memoji/…` URIs, which is right,
/// because an emoji sticker is generated on use and only ever exists as a recent.
///
/// CONFIRMED by donating one: `POST /api/v2/sticker` produced a `ZTYPE = 0` row, with the
/// `ZLIBRARYINDEX` above every existing one. So the inference above is not just consistent
/// with the store, it is what the store does.
package enum StickerShelf: String, Sendable, CaseIterable {
  /// Recently used. Emoji and Memoji stickers only ever appear here.
  case recent
  /// The sticker drawer: what the user made and kept. Syncs through iCloud.
  case saved

  var storedType: Int {
    switch self {
    case .recent: 0
    case .saved: 1
    }
  }

  static func shelf(forStoredType type: Int) -> StickerShelf? {
    StickerShelf.allCases.first { $0.storedType == type }
  }
}

/// One rendition of a sticker. A sticker has at least one and often two.
///
/// Messages writes two for a sticker it made itself (a full-size `still` HEIC and a small
/// `keyboard` PNG for the picker) and one with an EMPTY role for the emoji and Memoji rows.
/// A client picking a rendition should ask for a role and fall back to the preferred one,
/// which is what `bytes(identifier:role:)` does.
package struct StickerRepresentationRow: Sendable, Equatable {
  package let identifier: String
  package let role: String
  package let uti: String
  package let width: Double
  package let height: Double
  package let byteCount: Int
  package let isPreferred: Bool
  /// `ZMANAGEDREPRESENTATION.Z_PK`, which `representationBytes(key:)` reads the bytes back by.
  /// Nil when the store reported none; such a rendition can still be listed but not chosen
  /// by size.
  package let key: Int?

  package init(
    identifier: String, role: String, uti: String, width: Double, height: Double,
    byteCount: Int, isPreferred: Bool, key: Int? = nil
  ) {
    self.identifier = identifier
    self.role = role
    self.uti = uti
    self.width = width
    self.height = height
    self.byteCount = byteCount
    self.isPreferred = isPreferred
    self.key = key
  }

  /// The role Messages uses for a full-size rendition.
  package static let stillRole = "com.apple.stickers.role.still"
  /// The role Messages uses for the picker thumbnail.
  package static let keyboardRole = "com.apple.stickers.role.keyboard"
}

package struct StickerRow: Sendable, Equatable {
  package let identifier: String
  package let shelf: StickerShelf
  /// `sticker:///emoji/identifier/📀`, `sticker:///memoji/cow/…`,
  /// `sticker:///user/identifier/<UUID>`. The most useful single field for a client: it is
  /// what says whether this is an emoji, a Memoji or something the user made.
  package let externalURI: String
  package let name: String?
  /// What VoiceOver reads. Messages fills it in from its own subject recognition, so it
  /// reads like `loudly crying face`, and it is what the picker's search matches on.
  package let accessibilityName: String?
  package let searchText: String?
  package let byteCount: Int
  /// -1 on a plain sticker; 0 or more when an effect is applied.
  package let effect: Int
  package let createdAt: Date?
  package let lastUsedAt: Date?
  /// The store's own ordering value within a shelf. Larger is more recent.
  package let libraryIndex: Double?
  package let attributionName: String?
  package let attributionBundleID: String?
  /// Settable inside the module because a sticker is read before its representations are:
  /// their query needs the sticker's key.
  package internal(set) var representations: [StickerRepresentationRow]

  package init(
    identifier: String, shelf: StickerShelf, externalURI: String, name: String?,
    accessibilityName: String?, searchText: String?, byteCount: Int, effect: Int,
    createdAt: Date?, lastUsedAt: Date?, libraryIndex: Double?, attributionName: String?,
    attributionBundleID: String?, representations: [StickerRepresentationRow]
  ) {
    self.identifier = identifier
    self.shelf = shelf
    self.externalURI = externalURI
    self.name = name
    self.accessibilityName = accessibilityName
    self.searchText = searchText
    self.byteCount = byteCount
    self.effect = effect
    self.createdAt = createdAt
    self.lastUsedAt = lastUsedAt
    self.libraryIndex = libraryIndex
    self.attributionName = attributionName
    self.attributionBundleID = attributionBundleID
    self.representations = representations
  }
}

extension RowSource {
  /// `stickersd`'s store. The sticker queries select its `Z_PK` as `pk`, which is the key a
  /// bad cell is logged with; a representation row carries none.
  static let stickerStore = RowSource(
    file: "stickers.stickerdb", summary: "the sticker store", keyColumn: "pk")
}

package struct StickerRepository: Sendable {

  // Internal rather than private, with `schema`, `nonEmpty` and `coreDataDate` below: the
  // Genmoji reads in `StickerRepository+Genmoji.swift` share them, and `private` is file-scoped.
  let database: ReadOnlyDatabase

  /// The two tables' columns, read once when the store was opened. Every select list is
  /// built from it; see `IntrospectedSchema`.
  let schema: IntrospectedSchema

  /// The tables every query here reads.
  static let stickerTable = "ZMANAGEDSTICKER"
  static let representationTable = "ZMANAGEDREPRESENTATION"

  package init(database: ReadOnlyDatabase, schema: IntrospectedSchema) {
    self.database = database
    self.schema = schema
    self.stickerColumns = schema.selectSubstitutingNull(
      Self.stickerColumnsWanted, from: Self.stickerTable, alias: "s")
    self.representationColumns = schema.selectSubstitutingNull(
      Self.representationColumnsWanted, from: Self.representationTable, alias: "r")
  }

  /// Opens a repository over `database`, reading the store's schema once.
  package static func open(database: ReadOnlyDatabase) async throws -> StickerRepository {
    StickerRepository(
      database: database,
      schema: try await IntrospectedSchema.detect(
        in: database, tables: [stickerTable, representationTable]))
  }

  /// Where `stickersd` keeps the store, under the user's home.
  ///
  /// A group container, so reading it needs Full Disk Access: the same grant chat.db needs,
  /// which this server already requires and checks for. It is absent on a Mac that has never
  /// had a sticker, which is a store with nothing in it rather than an error.
  package static func defaultPath(
    home: URL = URL(fileURLWithPath: ApplicationSupport.realHomeDirectory)
  )
    -> String
  {
    home
      .appendingPathComponent("Library/Group Containers/com.apple.stickersd.group")
      .appendingPathComponent("Stickers/stickers.stickerdb")
      .path
  }

  // MARK: - Columns
  //
  // Named rather than starred, and the identifier columns are BLOBs holding raw 16-byte
  // UUIDs; hence `hex()` in SQL and `Self.uuid(...)` on the way out.

  // The columns each query wants, as (alias, column) pairs.
  //
  // **`stickers.stickerdb` is Apple's, it is NEWER than chat.db, and it had no schema
  // profile.** The header of this file says as much: the store did not exist before Sonoma,
  // so a column here is if anything more likely to move than one in `chat.db`, and every
  // chat.db query goes through `SchemaProfile.select`. These named fourteen columns outright,
  // with no introspection and no fallback, and this file's own tests say the queries are
  // exercised against a live Mac rather than in the suite. That Mac runs macOS 26. If any of
  // those columns arrived after Sonoma, every sticker route answers 500 with "no such
  // column" on the deployment floor, which is exactly the failure `supportsScheduledMessages`
  // was added to prevent for Send Later.
  //
  // So the list is filtered by what the table actually has: a column the store does not carry
  // is selected as NULL, which the row decoder already handles, and the feature degrades by
  // one field instead of failing altogether. NULL rather than left out, because the sticker
  // routes send every key on every response; see `IntrospectedSchema`.
  private static let stickerColumnsWanted: [(name: String, expression: String)] = [
    ("pk", "Z_PK"), ("type", "ZTYPE"), ("identifier", "hex(ZIDENTIFIER)"),
    ("externalURI", "ZEXTERNALURI"), ("name", "ZNAME"),
    ("accessibilityName", "ZACCESSIBILITYNAME"), ("searchText", "ZSEARCHTEXT"),
    ("byteCount", "ZBYTECOUNT"), ("effect", "ZEFFECT"),
    ("createdAt", "ZCREATIONDATE"), ("lastUsedAt", "ZLASTUSEDDATE"),
    ("libraryIndex", "ZLIBRARYINDEX"), ("attributionName", "ZATTRIBUTIONNAME"),
    ("attributionBundleID", "ZATTRIBUTIONBUNDLEIDENTIFIER"),
  ]

  private static let representationColumnsWanted: [(name: String, expression: String)] = [
    ("key", "Z_PK"), ("sticker", "ZSTICKER"), ("identifier", "hex(ZIDENTIFIER)"), ("role", "ZROLE"),
    ("uti", "ZUTI"), ("width", "ZSIZE_W"), ("height", "ZSIZE_H"),
    ("byteCount", "ZBYTECOUNT"), ("isPreferred", "ZISPREFERRED"),
  ]

  /// The select lists, built once at init from `schema`.
  private let stickerColumns: String
  private let representationColumns: String

  /// Every sticker on the given shelves, newest first.
  ///
  /// Ordered by `ZLIBRARYINDEX` rather than by date because that is the store's own
  /// ordering (it is what the picker shows) and it does not always agree with
  /// `ZLASTUSEDDATE`. The date is reported too, so a client that wants recency can sort
  /// on it.
  ///
  /// Representations are fetched in ONE query for the whole page and joined in memory,
  /// rather than a query per sticker: a store with a few hundred stickers would otherwise
  /// be a few hundred round trips for a list nobody paged.
  package func stickers(
    shelves: Set<StickerShelf> = Set(StickerShelf.allCases),
    limit: Int = 100,
    offset: Int = 0
  ) async throws -> [StickerRow] {
    guard !shelves.isEmpty else { return [] }
    let types = shelves.map(\.storedType).sorted()
    let sql: SQL = """
      SELECT \(sql: stickerColumns) FROM ZMANAGEDSTICKER s
      WHERE s.ZTYPE IN (\(SQL.list(types)))
      ORDER BY s.ZLIBRARYINDEX DESC, s.Z_PK DESC
      LIMIT \(limit) OFFSET \(offset)
      """
    let representationList = representationColumns

    return try await database.read { db in
      let rows = try Row.fetchAll(db, SQLRequest<Row>(literal: sql))
      let stored = rows.mapRows(in: .stickerStore, StoredSticker.init).compactMap { $0 }
      return Self.assemble(
        stored,
        representations: try Self.representations(
          db, stickerKeys: stored.map(\.key), columns: representationList))
    }
  }

  /// How many stickers each shelf holds, so a client can page without walking the store.
  package func counts() async throws -> [StickerShelf: Int] {
    try await database.read { db in
      var counts: [StickerShelf: Int] = [:]
      let rows = try Row.fetchAll(
        db, sql: "SELECT ZTYPE AS type, COUNT(*) AS total FROM ZMANAGEDSTICKER GROUP BY ZTYPE")
      let tallies = rows.mapRows(in: .stickerStore) {
        (type: $0.optional("type") as Int?, total: $0.optional("total") as Int?)
      }
      for tally in tallies {
        guard let type = tally.type, let shelf = StickerShelf.shelf(forStoredType: type)
        else { continue }
        counts[shelf] = tally.total ?? 0
      }
      return counts
    }
  }

  /// One sticker by identifier, with its representations.
  ///
  /// The identifier is matched against the hex of the UUID blob, so a client may send the
  /// canonical dashed form or bare hex; both normalize to the same 32 characters.
  package func sticker(identifier: String) async throws -> StickerRow? {
    guard let hex = Self.hex(identifier) else { return nil }
    let columns = stickerColumns
    let representationList = representationColumns
    return try await database.read { db in
      guard
        let row = try Row.fetchOne(
          db,
          sql: """
            SELECT \(columns) FROM ZMANAGEDSTICKER s
            WHERE hex(s.ZIDENTIFIER) = ? LIMIT 1
            """,
          arguments: [hex]
        ), let stored = row.mapped(in: .stickerStore, StoredSticker.init)
      else { return nil }
      return Self.assemble(
        [stored],
        representations: try Self.representations(
          db, stickerKeys: [stored.key], columns: representationList)
      ).first
    }
  }

  /// One sticker by its `ZEXTERNALURI`, which is how a DONATION is found again.
  ///
  /// `donateStickerToRecents…` takes an identifier and does NOT file the row under it: the
  /// store mints its own row identifier and records the one it was given as the external
  /// URI, exactly as it does for the saved sticker a recent points back at. Measured:
  /// answering with the donation's identifier makes every read of it 404.
  ///
  /// Newest first, because an image donated twice is two rows with the same URI and the
  /// caller means the one it just made.
  package func sticker(externalURI: String) async throws -> StickerRow? {
    let columns = stickerColumns
    let representationList = representationColumns
    return try await database.read { db in
      guard
        let row = try Row.fetchOne(
          db,
          sql: """
            SELECT \(columns) FROM ZMANAGEDSTICKER s
            WHERE s.ZEXTERNALURI = ? ORDER BY s.Z_PK DESC LIMIT 1
            """,
          arguments: [externalURI]
        ), let stored = row.mapped(in: .stickerStore, StoredSticker.init)
      else { return nil }
      return Self.assemble(
        [stored],
        representations: try Self.representations(
          db, stickerKeys: [stored.key], columns: representationList)
      ).first
    }
  }

  /// The identifiers of a saved sticker's recent copies, oldest first.
  ///
  /// Using a saved sticker writes a `recent` row with an identifier of its own, whose external
  /// URI points back at the saved one as `sticker:///user/identifier/<UUID>`. That URI is
  /// usually the saved row's own external URI too; both are matched, so a saved row whose URI
  /// names something else still finds the copies that name IT. Only `recent` rows: two saved
  /// rows sharing a URI are two stickers, not a sticker and its copy. Empty for a recent.
  package func recentCopies(of sticker: StickerRow) async throws -> [String] {
    guard sticker.shelf == .saved else { return [] }
    let uris = [sticker.externalURI, Self.userURIPrefix + sticker.identifier]
    return try await database.read { db in
      let rows = try Row.fetchAll(
        db,
        SQLRequest<Row>(
          literal: """
            SELECT s.Z_PK AS pk, hex(s.ZIDENTIFIER) AS identifier FROM ZMANAGEDSTICKER s
            WHERE s.ZTYPE = \(StickerShelf.recent.storedType) AND s.ZEXTERNALURI IN (\(SQL.list(uris)))
            ORDER BY s.Z_PK
            """))
      return rows.mapRows(in: .stickerStore) { Self.uuid($0.optional("identifier")) }
        .compactMap { $0 }
    }
  }

  /// The image bytes of one rendition, and its UTI so a caller can name a content type.
  ///
  /// `role` picks the rendition. Nil takes the preferred one, which is the full-size
  /// rendition for a sticker Messages made and the only one for an emoji sticker. A role
  /// nothing matches falls back to preferred rather than 404ing, because "this sticker has
  /// no keyboard thumbnail" is not the same as "there is no such sticker" and a client
  /// asking for a thumbnail wants an image either way.
  package func bytes(identifier: String, role: String? = nil) async throws -> (
    data: Data, uti: String, role: String
  )? {
    guard let hex = Self.hex(identifier) else { return nil }
    return try await database.read { db in
      // ZDATA is read only here, never in a list query: these blobs are hundreds of
      // kilobytes each and a page of them would be tens of megabytes of nothing.
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT r.ZROLE AS role, r.ZUTI AS uti, r.ZISPREFERRED AS isPreferred,
                 r.ZDATA AS data
          FROM ZMANAGEDREPRESENTATION r
          JOIN ZMANAGEDSTICKER s ON s.Z_PK = r.ZSTICKER
          WHERE hex(s.ZIDENTIFIER) = ?
          ORDER BY r.ZINDEX ASC
          """,
        arguments: [hex]
      ).mapRows(in: .stickerStore) { r in
        (
          role: r.optional("role") as String?, uti: r.optional("uti") as String?,
          isPreferred: (r.optional("isPreferred") as Int? ?? 0) != 0,
          data: r.optional("data") as Data?
        )
      }
      guard !rows.isEmpty else { return nil }
      let chosen =
        role.flatMap { wanted in rows.first { $0.role == wanted } }
        ?? rows.first { $0.isPreferred }
        ?? rows[0]
      guard let data = chosen.data, !data.isEmpty else { return nil }
      return (
        data: data,
        uti: Self.contentType(declared: chosen.uti, of: data),
        role: chosen.role ?? ""
      )
    }
  }

  /// The bytes of one rendition, by the key its row reported (`StickerRepresentationRow.key`),
  /// with its UTI so a caller can name a content type.
  ///
  /// The way to read bytes once a rendition has been chosen from the metadata, so only the
  /// one blob is read. `bytes(identifier:role:)` reads every rendition's to pick one.
  package func representationBytes(key: Int) async throws -> (data: Data, uti: String)? {
    try await database.read { db in
      let row = try Row.fetchOne(
        db,
        sql: """
          SELECT r.ZUTI AS uti, r.ZDATA AS data FROM ZMANAGEDREPRESENTATION r WHERE r.Z_PK = ?
          """,
        arguments: [key])
      guard
        let read = row?.mapped(
          in: .stickerStore,
          { (uti: $0.optional("uti") as String?, data: $0.optional("data") as Data?) }),
        let data = read.data, !data.isEmpty
      else { return nil }
      return (data, Self.contentType(declared: read.uti, of: data))
    }
  }

  // MARK: - Assembly

  private static func representations(
    _ db: Database, stickerKeys: [Int], columns: String
  ) throws -> [Int: [StickerRepresentationRow]] {
    guard !stickerKeys.isEmpty else { return [:] }
    var rows: [Row] = []
    for chunk in stickerKeys.chunked(into: ChatDatabase.hydrationChunk) {
      rows.append(
        contentsOf: try Row.fetchAll(
          db,
          SQLRequest<Row>(
            literal: """
              SELECT \(sql: columns) FROM ZMANAGEDREPRESENTATION r
              WHERE r.ZSTICKER IN (\(SQL.list(chunk)))
              ORDER BY r.ZSTICKER ASC, r.ZINDEX ASC
              """)))
    }
    let renditions = rows.mapRows(in: .stickerStore) { r in
      (
        key: r.optional("sticker") as Int?,
        row: StickerRepresentationRow(
          identifier: uuid(r.optional("identifier")) ?? "",
          role: r.optional("role") ?? "",
          uti: r.optional("uti") ?? "",
          width: r.optional("width") ?? 0,
          height: r.optional("height") ?? 0,
          byteCount: r.optional("byteCount") ?? 0,
          isPreferred: (r.optional("isPreferred") as Int? ?? 0) != 0,
          key: r.optional("key")
        )
      )
    }
    var byKey: [Int: [StickerRepresentationRow]] = [:]
    for rendition in renditions {
      guard let key = rendition.key else { continue }
      byKey[key, default: []].append(rendition.row)
    }
    return byKey
  }

  /// A `ZMANAGEDSTICKER` row with its key, read before its representations, which need it.
  ///
  /// Nil for a row with no key, no identifier or a shelf this server does not know, which
  /// the listing leaves out: a cell that will not convert reads as NULL, so a mistyped key
  /// drops its row rather than the whole page.
  private struct StoredSticker {
    let key: Int
    var sticker: StickerRow

    init?(_ r: MappedRow) {
      guard let key: Int = r.optional("pk"),
        let identifier = StickerRepository.uuid(r.optional("identifier")),
        let shelf = StickerShelf.shelf(forStoredType: r.optional("type") ?? -1)
      else { return nil }
      self.key = key
      sticker = StickerRow(
        identifier: identifier,
        shelf: shelf,
        externalURI: r.optional("externalURI") ?? "",
        name: StickerRepository.nonEmpty(r.optional("name")),
        accessibilityName: StickerRepository.nonEmpty(r.optional("accessibilityName")),
        searchText: StickerRepository.nonEmpty(r.optional("searchText")),
        byteCount: r.optional("byteCount") ?? 0,
        effect: r.optional("effect") ?? -1,
        createdAt: StickerRepository.coreDataDate(r.optional("createdAt")),
        lastUsedAt: StickerRepository.coreDataDate(r.optional("lastUsedAt")),
        libraryIndex: r.optional("libraryIndex"),
        attributionName: StickerRepository.nonEmpty(r.optional("attributionName")),
        attributionBundleID: StickerRepository.nonEmpty(r.optional("attributionBundleID")),
        representations: []
      )
    }
  }

  private static func assemble(
    _ stored: [StoredSticker], representations: [Int: [StickerRepresentationRow]]
  ) -> [StickerRow] {
    stored.map { entry in
      var sticker = entry.sticker
      sticker.representations = representations[entry.key] ?? []
      return sticker
    }
  }

  /// The UTI a download is served as: the row's own, or, when the row has none, what the
  /// bytes say they are.
  ///
  /// Not a guessed constant. The bytes are in hand, and a rendition whose row names no type
  /// is still an image ImageIO can identify; naming it PNG regardless would serve a HEIC
  /// under the wrong content type. Bytes ImageIO does not recognize are `public.data`, which
  /// is served as `application/octet-stream`: true, if unhelpful. The listing reads no
  /// `ZDATA`, so it reports what the row says and nothing more.
  static func contentType(declared: String?, of data: Data) -> String {
    if let declared, !declared.isEmpty { return declared }
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let type = CGImageSourceGetType(source)
    else { return "public.data" }
    return type as String
  }

  static func nonEmpty(_ value: String?) -> String? {
    guard let value, !value.isEmpty else { return nil }
    return value
  }

  /// Core Data's own epoch, which is 2001-01-01: the same one chat.db uses for seconds.
  static func coreDataDate(_ value: Double?) -> Date? {
    guard let value, value > 0 else { return nil }
    return Date(timeIntervalSinceReferenceDate: value)
  }

  /// 32 hex characters, from either a dashed UUID or bare hex. Nil for anything else, which
  /// is how a malformed identifier becomes a 404 rather than a query.
  static func hex(_ identifier: String) -> String? {
    let stripped = identifier.replacingOccurrences(of: "-", with: "").uppercased()
    guard stripped.count == 32, stripped.allSatisfy(\.isHexDigit) else { return nil }
    return stripped
  }

  /// The dashed UUID for a 32-character hex string, so a client sees the same identifier
  /// shape everywhere rather than raw blob hex.
  static func uuid(_ hex: String?) -> String? {
    guard let hex, hex.count == 32, hex.allSatisfy(\.isHexDigit) else { return nil }
    let characters = Array(hex.uppercased())
    let groups = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32]
    return groups.map { String(characters[$0]) }.joined(separator: "-")
  }
}
