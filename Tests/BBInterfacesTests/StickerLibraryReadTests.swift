//  StickerLibraryReadTests
//  The sticker library's reads, through `StickerInterface` and without HTTP: the page and its
//  shelf totals, one sticker, the image and its cache answer, and a Mac with no store.
//
//  The listing and lookup run over `StickerDeletionTests.Store` (two saved stickers, three
//  recents). The image runs over a store of its own with one PNG rendition, so that the
//  current-copy answer can be shown to read no bytes: the bytes are taken out of the store
//  between two requests, and only the request that needs them notices.

import BBCore
import BBIMessage
import BBInterfaces
import BBPersistence
import BBTestSupport
import Foundation
import GRDB
import Testing
import UniformTypeIdentifiers

@Suite("Sticker library reads")
struct StickerLibraryReadTests {

  // MARK: - No store

  @Test("No store is an empty library with a reason, and a 404 for anything named")
  func noStore() async throws {
    let stickers = StickerInterface(
      subscription: .unenforced, staging: InterfaceFixtures.staging, privateAPI: nil,
      repository: nil)

    guard
      case .unavailable(let reason) = try await stickers.library(
        shelves: Set(StickerShelf.allCases), limit: 100, offset: 0)
    else {
      Issue.record("a Mac with no store listed something")
      return
    }
    #expect(reason == StickerInterface.absentSentence)

    let detail = await #expect(throws: InterfaceError.self) {
      _ = try await stickers.sticker(identifier: StickerDeletionTests.saved)
    }
    #expect(detail == .notFound(StickerInterface.absentSentence))
    let image = await #expect(throws: InterfaceError.self) {
      _ = try await stickers.image(
        identifier: StickerDeletionTests.saved, role: nil, size: nil, format: .compatible,
        isCurrent: { _ in false })
    }
    #expect(image == .notFound(StickerInterface.absentSentence))
  }

  // MARK: - Listing and lookup

  @Test("A page reports both shelves' totals whichever shelves it lists")
  func pageCarriesBothShelves() async throws {
    let store = try StickerDeletionTests.Store()
    defer { store.remove() }
    let stickers = StickerInterface(
      subscription: .unenforced, staging: InterfaceFixtures.staging, privateAPI: nil,
      repository: try await store.repository())

    guard
      case .page(let saved) = try await stickers.library(
        shelves: [.saved], limit: 100, offset: 0)
    else {
      Issue.record("the store was reported absent")
      return
    }
    #expect(
      Set(saved.stickers.map(\.identifier))
        == [StickerDeletionTests.saved, StickerDeletionTests.otherSaved])
    #expect(saved.total == 2)
    #expect(saved.saved == 2)
    #expect(saved.recent == 3)

    guard
      case .page(let everything) = try await stickers.library(
        shelves: Set(StickerShelf.allCases), limit: 2, offset: 0)
    else {
      Issue.record("the store was reported absent")
      return
    }
    // The page is the window; the total is every sticker the shelves hold.
    #expect(everything.stickers.count == 2)
    #expect(everything.total == 5)
  }

  @Test("A sticker is found by its identifier, and an unknown one is a 404 naming it")
  func lookup() async throws {
    let store = try StickerDeletionTests.Store()
    defer { store.remove() }
    let stickers = StickerInterface(
      subscription: .unenforced, staging: InterfaceFixtures.staging, privateAPI: nil,
      repository: try await store.repository())

    #expect(
      try await stickers.sticker(identifier: StickerDeletionTests.emoji).identifier
        == StickerDeletionTests.emoji)
    let error = await #expect(throws: InterfaceError.self) {
      _ = try await stickers.sticker(identifier: StickerDeletionTests.unknown)
    }
    #expect(
      error
        == .notFound("this Mac has no sticker with identifier \(StickerDeletionTests.unknown)"))
  }

  // MARK: - The image

  @Test("A current copy is answered from the metadata, without reading the bytes")
  func currentCopyReadsNothing() async throws {
    let path = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-sticker-read-\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }
    let png = try StickerImageTests.makeImage(.png, edge: 64, alpha: true)
    let queue = try DatabaseQueue(path: path)
    try await queue.write { db in
      try db.execute(
        sql: """
          CREATE TABLE ZMANAGEDSTICKER (
              Z_PK INTEGER PRIMARY KEY, ZTYPE INTEGER, ZIDENTIFIER BLOB, ZEXTERNALURI VARCHAR
          );
          CREATE TABLE ZMANAGEDREPRESENTATION (
              Z_PK INTEGER PRIMARY KEY, ZSTICKER INTEGER, ZIDENTIFIER BLOB, ZROLE VARCHAR,
              ZUTI VARCHAR, ZSIZE_W FLOAT, ZSIZE_H FLOAT, ZBYTECOUNT INTEGER,
              ZISPREFERRED INTEGER, ZINDEX INTEGER, ZDATA BLOB
          );
          INSERT INTO ZMANAGEDSTICKER VALUES
              (1, 1, X'7608FF1D006B4E00B15ADDB5001BCBF6', 'sticker:///user/identifier/a');
          """)
      try db.execute(
        sql: "INSERT INTO ZMANAGEDREPRESENTATION VALUES (?, 1, NULL, ?, ?, ?, ?, 0, ?, ?, ?)",
        arguments: [10, StickerRepresentationRow.stillRole, "public.png", 64, 64, 1, 0, png])
    }
    let stickers = StickerInterface(
      subscription: .unenforced, staging: InterfaceFixtures.staging, privateAPI: nil,
      repository: try await StickerRepository.open(database: try ReadOnlyDatabase(path: path)))
    let identifier = StickerImageTests.stickerID

    guard
      case .image(let image, let tag) = try await stickers.image(
        identifier: identifier, role: nil, size: nil, format: .original,
        isCurrent: { _ in false })
    else {
      Issue.record("a client holding nothing was told its copy is current")
      return
    }
    #expect(image.data == png)
    #expect(image.contentType == "image/png")

    // The bytes go; the metadata the tag is made from stays.
    try await queue.write { db in
      try db.execute(sql: "UPDATE ZMANAGEDREPRESENTATION SET ZDATA = NULL")
    }
    try queue.close()

    var asked: [String] = []
    let current = try await stickers.image(
      identifier: identifier, role: nil, size: nil, format: .original,
      isCurrent: {
        asked.append($0)
        return $0 == tag
      })
    #expect(current == .current(tag: tag))
    #expect(asked == [tag])

    // The control: the request that does need the bytes finds them gone.
    let error = await #expect(throws: InterfaceError.self) {
      _ = try await stickers.image(
        identifier: identifier, role: nil, size: nil, format: .original,
        isCurrent: { _ in false })
    }
    #expect(error == .notFound("this Mac has no sticker image for identifier \(identifier)"))
  }

  // MARK: - Reading the request

  @Test("`source` reads as shelves, and a name that is not one is refused")
  func shelvesFromTheRequest() throws {
    let every = Set(StickerShelf.allCases)
    #expect(try StickerInterface.shelves(v1: nil) == every)
    #expect(try StickerInterface.shelves(v1: "") == every)
    #expect(try StickerInterface.shelves(v1: "ALL") == every)
    #expect(try StickerInterface.shelves(v1: "saved, recent") == every)
    #expect(try StickerInterface.shelves(v1: "saved") == [.saved])
    let error = #expect(throws: InterfaceError.self) {
      _ = try StickerInterface.shelves(v1: "saved,pinned")
    }
    #expect(error == .invalidRequest("`source` must be `saved`, `recent` or `all`; not `pinned`"))
  }
}
