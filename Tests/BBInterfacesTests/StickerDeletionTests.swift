//  StickerDeletionTests
//  Which rows a sticker deletion takes, and when it is allowed to say it is done.
//
//  The store is a fixture shaped like a live one: a saved sticker with two recent copies
//  pointing back at it through `ZEXTERNALURI`, an emoji recent of its own, and a second saved
//  sticker that must survive. The helper is `GenmojiLibraryInterfaceTests.RemovingHelper`,
//  which removes rows the way `stickersd` would, or not at all.

import BBCore
import BBIMessage
import BBInterfaces
import BBPersistence
import BBTestSupport
import Foundation
import GRDB
import Testing

@Suite("Sticker deletion")
struct StickerDeletionTests {

  typealias RemovingHelper = GenmojiLibraryInterfaceTests.RemovingHelper

  static let saved = "11111111-2222-4333-8444-555555555555"
  static let firstCopy = "22222222-3333-4444-8555-666666666666"
  static let secondCopy = "33333333-4444-4555-8666-777777777777"
  static let emoji = "44444444-5555-4666-8777-888888888888"
  static let otherSaved = "55555555-6666-4777-8888-999999999999"
  static let unknown = "66666666-7777-4888-9999-AAAAAAAAAAAA"

  @Test("A saved sticker takes its recent copies with it, and nothing else")
  func savedTakesItsCopies() async throws {
    let store = try Store()
    defer { store.remove() }
    let helper = RemovingHelper(path: store.path, removes: true)

    let deleted = try await store.interface(helper).delete(identifier: Self.saved)

    #expect(deleted.identifier == Self.saved)
    #expect(deleted.shelf == .saved)
    #expect(deleted.removedIdentifiers == [Self.saved, Self.firstCopy, Self.secondCopy])
    #expect(helper.asked == [[Self.saved, Self.firstCopy, Self.secondCopy]])
    #expect(try await store.remaining() == [Self.emoji, Self.otherSaved])
  }

  @Test("A recent copy goes alone, leaving the saved sticker it copies")
  func recentGoesAlone() async throws {
    let store = try Store()
    defer { store.remove() }
    let helper = RemovingHelper(path: store.path, removes: true)

    let deleted = try await store.interface(helper).delete(identifier: Self.firstCopy)

    #expect(deleted.shelf == .recent)
    #expect(deleted.removedIdentifiers == [Self.firstCopy])
    #expect(
      try await store.remaining() == [Self.saved, Self.secondCopy, Self.emoji, Self.otherSaved])
  }

  @Test("Bare hex names the same sticker, and the answer is in the dashed form")
  func bareHex() async throws {
    let store = try Store()
    defer { store.remove() }
    let helper = RemovingHelper(path: store.path, removes: true)
    let bare = Self.emoji.replacingOccurrences(of: "-", with: "").lowercased()

    let deleted = try await store.interface(helper).delete(identifier: bare)

    #expect(deleted.identifier == Self.emoji)
    #expect(helper.asked == [[Self.emoji]])
  }

  @Test("A removal the store does not reflect is refused, not reported as done")
  func unconfirmedRemovalIsRefused() async throws {
    let store = try Store()
    defer { store.remove() }
    let helper = RemovingHelper(path: store.path, removes: false)

    do {
      _ = try await store.interface(helper, confirmation: .every(.milliseconds(1), attempts: 2))
        .delete(identifier: Self.saved)
      Issue.record("a removal that changed nothing was reported as done")
    } catch InterfaceError.declined(_, let reason) {
      #expect(reason == "not_removed")
    }
  }

  @Test("An unknown sticker, or no store, is not found before the helper is asked")
  func notFoundFirst() async throws {
    let store = try Store()
    defer { store.remove() }
    let helper = RemovingHelper(path: store.path, removes: true)

    await #expect(throws: InterfaceError.self) {
      try await store.interface(helper).delete(identifier: Self.unknown)
    }
    await #expect(throws: InterfaceError.self) {
      try await store.interface(helper).delete(identifier: "not-an-identifier")
    }
    let error = await #expect(throws: InterfaceError.self) {
      try await StickerInterface(
        subscription: .unenforced, staging: InterfaceFixtures.staging, privateAPI: helper,
        repository: nil
      )
      .delete(identifier: Self.saved)
    }
    #expect(error == .notFound(StickerInterface.absentSentence))
    #expect(helper.asked.isEmpty)
  }

  @Test("With no helper, deleting is the gate's refusal and the store is untouched")
  func missingHelperIsTheGate() async throws {
    let store = try Store()
    defer { store.remove() }

    let error = await #expect(throws: InterfaceError.self) {
      try await StickerInterface(
        subscription: .unenforced, staging: InterfaceFixtures.staging, privateAPI: nil,
        repository: try await store.repository()
      ).delete(identifier: Self.saved)
    }
    #expect(error == .helperUnavailable(feature: "removing a sticker"))
    #expect(try await store.remaining().count == 5)
  }

  // MARK: - The store

  struct Store {
    let path: String

    init() throws {
      path =
        FileManager.default.temporaryDirectory
        .appendingPathComponent("bb-sticker-delete-\(UUID().uuidString).sqlite").path
      func blob(_ identifier: String) -> String {
        "X'" + identifier.replacingOccurrences(of: "-", with: "") + "'"
      }
      let user = "sticker:///user/identifier/"
      let queue = try DatabaseQueue(path: path)
      try queue.write { db in
        try db.execute(
          sql: """
            CREATE TABLE ZMANAGEDSTICKER (
                Z_PK INTEGER PRIMARY KEY, ZTYPE INTEGER, ZIDENTIFIER BLOB,
                ZEXTERNALURI VARCHAR, ZLIBRARYINDEX FLOAT
            );
            CREATE TABLE ZMANAGEDREPRESENTATION (
                Z_PK INTEGER PRIMARY KEY, ZSTICKER INTEGER, ZIDENTIFIER BLOB, ZROLE VARCHAR,
                ZUTI VARCHAR, ZSIZE_W FLOAT, ZSIZE_H FLOAT, ZBYTECOUNT INTEGER, ZINDEX INTEGER,
                ZDATA BLOB
            );
            INSERT INTO ZMANAGEDSTICKER VALUES
              (1, 1, \(blob(StickerDeletionTests.saved)),
               '\(user)\(StickerDeletionTests.saved)', 1),
              (2, 0, \(blob(StickerDeletionTests.firstCopy)),
               '\(user)\(StickerDeletionTests.saved)', 2),
              (3, 0, \(blob(StickerDeletionTests.secondCopy)),
               '\(user)\(StickerDeletionTests.saved)', 3),
              (4, 0, \(blob(StickerDeletionTests.emoji)), 'sticker:///emoji/identifier/x', 4),
              (5, 1, \(blob(StickerDeletionTests.otherSaved)),
               '\(user)\(StickerDeletionTests.otherSaved)', 5);
            """)
      }
      try queue.close()
    }

    func remove() { try? FileManager.default.removeItem(atPath: path) }

    func repository() async throws -> StickerRepository {
      try await StickerRepository.open(database: try ReadOnlyDatabase(path: path))
    }

    func interface(
      _ helper: RemovingHelper,
      confirmation: RetrySchedule = StickerInterface.defaultRemovalConfirmation
    ) async throws -> StickerInterface {
      StickerInterface(
        subscription: .unenforced, staging: InterfaceFixtures.staging, privateAPI: helper,
        repository: try await repository(),
        removalConfirmation: confirmation)
    }

    /// The identifiers still in the store, in key order.
    func remaining() async throws -> [String] {
      try await repository().stickers(limit: 100).map(\.identifier).sorted {
        Self.order.firstIndex(of: $0) ?? 0 < Self.order.firstIndex(of: $1) ?? 0
      }
    }

    private static let order = [
      StickerDeletionTests.saved, StickerDeletionTests.firstCopy,
      StickerDeletionTests.secondCopy, StickerDeletionTests.emoji,
      StickerDeletionTests.otherSaved,
    ]
  }
}
