//  GenmojiWireShapeTests
//  The exact trees the Genmoji routes send: every key, every type, and `null` where a value
//  is missing rather than an absent key.
//
//  Pinned whole, with `==` on `JSONValue`, which tells `.int` from `.double` and `.null` from a
//  missing key: the properties a strict client decoder depends on and a key-set check cannot
//  see. The payloads are encoded from `ResponseShape` types, and this is what holds the
//  encoding to the bytes the routes sent when they were built by hand.

import BBCore
import BBGenmoji
import BBIMessage
import BBRouteContract
import Foundation
import Testing

@testable import BBInterfaces

@Suite("Genmoji wire shape")
struct GenmojiWireShapeTests {

  @Test("The status answer, available and refused")
  func status() {
    #expect(
      GenmojiInterface.serialize(GenmojiSupport.available(.playgroundSheet)).json
        == .object([
          "available": .bool(true), "reason": .string("available"), "detail": .null,
          "method": .string("playground_sheet"),
          "maximum_description_length": .int(GenmojiInterface.maximumDescriptionLength),
          "minimum_macos": .string("15.4"), "withdrawn_from_macos": .string("27"),
        ]))
    let withdrawn = GenmojiSupport.withdrawn
    #expect(
      GenmojiInterface.serialize(withdrawn).json
        == .object([
          "available": .bool(false), "reason": .string(withdrawn.reason),
          "detail": .string(withdrawn.refusal ?? ""), "method": .null,
          "maximum_description_length": .int(GenmojiInterface.maximumDescriptionLength),
          "minimum_macos": .string("15.4"), "withdrawn_from_macos": .string("27"),
        ]))
  }

  @Test("A created Genmoji")
  func created() {
    let png = Data([0x89, 0x50, 0x4E, 0x47])
    let staged = GenmojiInterface.StagedGenmoji(
      image: .init(png: png, width: 2, height: 3), filePath: "abc/genmoji-1.png")
    #expect(
      GenmojiInterface.serialize(GenmojiInterface.Created(description: "BB test", images: [staged]))
        .json
        == .object([
          "description": .string("BB test"),
          "images": .array([
            .object([
              "file_path": .string("abc/genmoji-1.png"), "content_type": .string("image/png"),
              "width": .int(2), "height": .int(3), "byte_count": .int(4),
              "data": .string(png.base64EncodedString()),
            ])
          ]),
        ]))
  }

  @Test("A library row, with and without its optional values")
  func row() {
    let bare = GenmojiRow(
      identifier: "11111111-2222-4333-8444-555555555555", description: "a teal circle",
      languageIdentifier: nil, createdAt: nil, lastUsedAt: nil, shelves: [.recent, .saved],
      stickerIdentifiers: ["11111111-2222-4333-8444-555555555555"],
      renditions: [
        GenmojiRendition(
          identifier: "R", role: "r", uti: "public.heic", width: 96, height: 96, byteCount: 1,
          key: 1),
        GenmojiRendition(
          identifier: "S", role: "s", uti: "public.heic", width: 40, height: 40, byteCount: 1,
          key: 2),
        GenmojiRendition(
          identifier: "T", role: "t", uti: "public.heic", width: 96, height: 96, byteCount: 1,
          key: 3),
      ])
    #expect(
      GenmojiLibraryInterface.serialize(bare).json
        == .object([
          "identifier": .string("11111111-2222-4333-8444-555555555555"),
          "description": .string("a teal circle"), "language": .null, "created_at": .null,
          "last_used_at": .null, "shelves": .array([.string("saved"), .string("recent")]),
          "sticker_identifiers": .array([.string("11111111-2222-4333-8444-555555555555")]),
          "sizes": .array([.int(40), .int(96)]),
        ]))
    let dated = GenmojiRow(
      identifier: "I", description: "d", languageIdentifier: "en_US",
      createdAt: Date(epochMilliseconds: 1_700_000_000_123),
      lastUsedAt: Date(epochMilliseconds: 1_700_000_000_456), shelves: [.saved],
      stickerIdentifiers: [], renditions: [])
    #expect(
      GenmojiLibraryInterface.serialize(dated).json
        == .object([
          "identifier": .string("I"), "description": .string("d"), "language": .string("en_US"),
          "created_at": .int(1_700_000_000_123), "last_used_at": .int(1_700_000_000_456),
          "shelves": .array([.string("saved")]), "sticker_identifiers": .array([]),
          "sizes": .array([]),
        ]))
  }

  @Test("A deletion and a batch")
  func deletionAndBatch() {
    #expect(
      GenmojiLibraryInterface.serialize(
        GenmojiLibraryInterface.Deleted(identifier: "I", stickerIdentifiers: ["A", "B"])
      ).json
        == .object([
          "identifier": .string("I"), "sticker_identifiers": .array([.string("A"), .string("B")]),
        ]))
    let image = GenmojiLibraryInterface.Image(
      identifier: "I", data: Data([1, 2]), contentType: "image/heic", width: 5, height: 6)
    #expect(
      GenmojiLibraryInterface.serialize(
        GenmojiLibraryInterface.Batch(images: [image], missing: ["M"])
      ).json
        == .object([
          "images": .array([
            .object([
              "identifier": .string("I"), "content_type": .string("image/heic"),
              "width": .int(5), "height": .int(6), "byte_count": .int(2),
              "data": .string(Data([1, 2]).base64EncodedString()),
            ])
          ]),
          "missing": .array([.string("M")]),
        ]))
  }
}
