//  StickerSchemaWireTests
//  A sticker store missing columns answers with the same keys as a full one, null-valued.
//
//  The sticker routes send every key on every response, and a store from a release that lacks
//  a column selects it as NULL (`IntrospectedSchema.selectSubstitutingNull`). So the wire
//  difference between the two stores must be values only, never a key. This is the opposite
//  of `chat.db`, where an absent column is an absent key; `MessageSerializerTests` pins that
//  side. Driven from real SQLite files through `StickerRepository` and the projection the
//  routes send.

import BBCore
import BBIMessage
import BBInterfaces
import BBPersistence
import BBRouteContract
import Foundation
import GRDB
import Testing

@Suite("Sticker wire shape across store schemas")
struct StickerSchemaWireTests {

  private static let identifier = "7608FF1D-006B-4E00-B15A-DDB5001BCBF6"

  /// A store with every column the queries name, or only the ones a row cannot do without.
  private func store(complete: Bool) async throws -> (path: String, repository: StickerRepository) {
    let path = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-sticker-wire-\(UUID().uuidString).sqlite").path
    let queue = try DatabaseQueue(path: path)
    let optional =
      complete
      ? """
      , ZNAME VARCHAR, ZACCESSIBILITYNAME VARCHAR, ZSEARCHTEXT VARCHAR, ZBYTECOUNT INTEGER,
      ZEFFECT INTEGER, ZCREATIONDATE FLOAT, ZLASTUSEDDATE FLOAT, ZLIBRARYINDEX FLOAT,
      ZATTRIBUTIONNAME VARCHAR, ZATTRIBUTIONBUNDLEIDENTIFIER VARCHAR
      """ : ""
    let optionalRendition =
      complete ? ", ZSIZE_W FLOAT, ZSIZE_H FLOAT, ZBYTECOUNT INTEGER, ZISPREFERRED INTEGER" : ""
    try await queue.write { db in
      try db.execute(
        sql: """
          CREATE TABLE ZMANAGEDSTICKER (
              Z_PK INTEGER PRIMARY KEY, ZTYPE INTEGER, ZIDENTIFIER BLOB, ZEXTERNALURI VARCHAR
              \(optional)
          );
          CREATE TABLE ZMANAGEDREPRESENTATION (
              Z_PK INTEGER PRIMARY KEY, ZSTICKER INTEGER, ZIDENTIFIER BLOB, ZROLE VARCHAR,
              ZUTI VARCHAR, ZINDEX INTEGER, ZDATA BLOB\(optionalRendition)
          );
          INSERT INTO ZMANAGEDSTICKER (Z_PK, ZTYPE, ZIDENTIFIER, ZEXTERNALURI) VALUES
              (1, 1, X'7608FF1D006B4E00B15ADDB5001BCBF6', 'sticker:///user/identifier/a');
          INSERT INTO ZMANAGEDREPRESENTATION
              (Z_PK, ZSTICKER, ZIDENTIFIER, ZROLE, ZUTI, ZINDEX, ZDATA) VALUES
              (5, 1, X'00000000000000000000000000000005', 'com.apple.stickers.role.still',
               'public.png', 0, X'00');
          """)
    }
    try queue.close()
    return (path, try await StickerRepository.open(database: try ReadOnlyDatabase(path: path)))
  }

  private func serialized(complete: Bool) async throws -> [String: JSONValue] {
    let (path, repository) = try await store(complete: complete)
    defer { try? FileManager.default.removeItem(atPath: path) }
    let sticker = try #require(try await repository.sticker(identifier: Self.identifier))
    guard case .object(let object) = StickerInterface.serialize(sticker).json else {
      Issue.record("a sticker did not serialize as an object")
      return [:]
    }
    return object
  }

  @Test("Every key a complete store sends, a store missing columns sends too")
  func keysDoNotDependOnTheSchema() async throws {
    let complete = try await serialized(complete: true)
    let sparse = try await serialized(complete: false)
    #expect(Set(sparse.keys) == Set(complete.keys))

    let completeRendition = try #require(complete["representations"]?.arrayValue?.first)
    let sparseRendition = try #require(sparse["representations"]?.arrayValue?.first)
    #expect(Set(sparseRendition.objectKeys) == Set(completeRendition.objectKeys))
  }

  @Test("A column the store lacks comes out as null or its default, as it always has")
  func absentColumnsHaveTheirValues() async throws {
    let sparse = try await serialized(complete: false)
    for key in [
      "name", "accessibility_name", "search_text", "created_at", "last_used_at",
      "library_index", "attribution_name", "attribution_bundle_id",
    ] {
      #expect(sparse[key] == .null, "\(key) should be null")
    }
    #expect(sparse["byte_count"] == .int(0))
    #expect(sparse["effect"] == .int(-1))
    let rendition = try #require(sparse["representations"]?.arrayValue?.first)
    #expect(rendition["width"] == .double(0))
    #expect(rendition["is_preferred"] == .bool(false))
  }
}
