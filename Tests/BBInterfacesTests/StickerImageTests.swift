//  StickerImageTests
//  `GET sticker/:id/image` sends what a client can decode, unless asked for the stored bytes.
//
//  Most stills here are TIFF rather than HEIC: TIFF is not a type every client opens, so it
//  takes the same conversion path a HEIC does, and ImageIO writes it on any Mac, with or without
//  an HEVC encoder. The two HEIC cases run where ImageIO can write HEIC and HEICS, and the
//  animated decision is also tested from traits so it is covered on a Mac that cannot.

import BBIMessage
import BBMediaFacts
import BBPersistence
import BBSerialization
import CoreGraphics
import Foundation
import GRDB
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import BBInterfaces

@Suite("Sticker images")
struct StickerImageTests {

  /// An `edge`-pixel square in `type`, `frames` times, with a transparent border when `alpha`
  /// is set. Left clear rather than merely translucent: an alpha channel that is opaque
  /// everywhere is one an encoder may drop, and HEIC's does.
  static func makeImage(
    _ type: UTType, edge: Int = 64, alpha: Bool, frames: Int = 1
  ) throws -> Data {
    let output = NSMutableData()
    let destination = try #require(
      CGImageDestinationCreateWithData(
        output as CFMutableData, type.identifier as CFString, frames, nil))
    for index in 0..<frames {
      let context = try #require(
        CGContext(
          data: nil, width: edge, height: edge, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: alpha
            ? CGImageAlphaInfo.premultipliedLast.rawValue
            : CGImageAlphaInfo.noneSkipLast.rawValue))
      context.setFillColor(
        CGColor(red: CGFloat(index) / CGFloat(frames), green: 0.5, blue: 0.5, alpha: 1))
      if alpha {
        context.fillEllipse(in: CGRect(x: 8, y: 8, width: edge - 16, height: edge - 16))
      } else {
        context.fill(CGRect(x: 0, y: 0, width: edge, height: edge))
      }
      CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    }
    #expect(CGImageDestinationFinalize(destination))
    return output as Data
  }

  static func canWrite(_ type: String) -> Bool {
    ((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []).contains(type)
  }

  /// What the bytes are and how large, as ImageIO reads them back.
  static func read(_ data: Data) throws -> (type: String, width: Int, hasAlpha: Bool) {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let properties = try #require(
      CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    return (
      try #require(CGImageSourceGetType(source) as String?),
      try #require(properties[kCGImagePropertyPixelWidth] as? Int),
      properties[kCGImagePropertyHasAlpha] as? Bool ?? false
    )
  }

  @Test("A still with transparency becomes a PNG that keeps it")
  func transparentStillBecomesPNG() throws {
    let tiff = try Self.makeImage(.tiff, alpha: true)
    let image = StickerInterface.image(
      from: (tiff, UTType.tiff.identifier), format: .compatible, size: nil)
    #expect(image.contentType == "image/png")
    let read = try Self.read(image.data)
    #expect(read.type == UTType.png.identifier)
    #expect(read.width == 64)
    #expect(read.hasAlpha)
  }

  @Test(
    "A real HEIC with transparency, a Genmoji's thumbnail, becomes a PNG",
    .enabled(if: canWrite("public.heic"), "ImageIO here has no HEIC encoder"))
  func realHEICBecomesPNG() throws {
    let heic = try Self.makeImage(.heic, edge: 96, alpha: true)
    let image = StickerInterface.image(
      from: (heic, UTType.heic.identifier), format: .compatible, size: nil)
    #expect(image.contentType == "image/png")
    let read = try Self.read(image.data)
    #expect(read.type == UTType.png.identifier)
    #expect(read.width == 96)
    #expect(read.hasAlpha)
  }

  @Test(
    "A real HEICS becomes an animated GIF, bounded when no size is asked for",
    .enabled(if: canWrite("public.heics"), "ImageIO here has no HEICS encoder"))
  func realHEICSBecomesGIF() throws {
    let heics = try Self.makeImage(
      try #require(UTType("public.heics")), edge: 600, alpha: true, frames: 3)
    let image = StickerInterface.image(
      from: (heics, "public.heics"), format: .compatible, size: nil)
    #expect(image.contentType == "image/gif")
    let source = try #require(CGImageSourceCreateWithData(image.data as CFData, nil))
    #expect(CGImageSourceGetCount(source) == 3)
    #expect(try Self.read(image.data).width == 512)
  }

  @Test("An opaque still becomes a JPEG")
  func opaqueStillBecomesJPEG() throws {
    let tiff = try Self.makeImage(.tiff, alpha: false)
    let image = StickerInterface.image(
      from: (tiff, UTType.tiff.identifier), format: .compatible, size: nil)
    #expect(image.contentType == "image/jpeg")
    #expect(try Self.read(image.data).type == UTType.jpeg.identifier)
  }

  @Test("A PNG is sent as stored, unless a size is asked for")
  func widelySupportedIsUntouched() throws {
    let png = try Self.makeImage(.png, alpha: true)
    let untouched = StickerInterface.image(
      from: (png, UTType.png.identifier), format: .compatible, size: nil)
    #expect(untouched.data == png)
    #expect(untouched.contentType == "image/png")

    let resized = StickerInterface.image(
      from: (png, UTType.png.identifier), format: .compatible, size: 16)
    #expect(resized.contentType == "image/png")
    #expect(try Self.read(resized.data).width == 16)
  }

  @Test("A size above the stored one is not an enlargement")
  func neverEnlarged() throws {
    let tiff = try Self.makeImage(.tiff, alpha: true)
    let image = StickerInterface.image(
      from: (tiff, UTType.tiff.identifier), format: .compatible, size: 512)
    #expect(try Self.read(image.data).width == 64)
  }

  @Test("`original` is the stored bytes and type, whatever size chose the rendition")
  func originalIsUntouched() throws {
    let tiff = try Self.makeImage(.tiff, alpha: true)
    for size in [nil, 32] as [Int?] {
      let image = StickerInterface.image(
        from: (tiff, UTType.tiff.identifier), format: .original, size: size)
      #expect(image.data == tiff)
      #expect(image.contentType == "image/tiff")
    }
  }

  // MARK: - Choosing a rendition

  static let stickerID = "7608FF1D-006B-4E00-B15A-DDB5001BCBF6"

  static func rendition(
    _ key: Int, role: String = "", width: Double, preferred: Bool = false
  ) -> StickerRepresentationRow {
    StickerRepresentationRow(
      identifier: "R\(key)", role: role, uti: "public.heic", width: width, height: width,
      byteCount: 0, isPreferred: preferred, key: key)
  }

  static func sticker(_ representations: [StickerRepresentationRow]) -> StickerRow {
    StickerRow(
      identifier: stickerID, shelf: .saved, externalURI: "sticker:///user/identifier/x",
      name: nil, accessibilityName: nil, searchText: nil, byteCount: 0, effect: -1,
      createdAt: nil, lastUsedAt: nil, libraryIndex: nil, attributionName: nil,
      attributionBundleID: nil, representations: representations)
  }

  /// A Genmoji-shaped sticker: a 1024 still that is preferred, a 320, and a 96 keyboard.
  static let genmojiShaped = [
    rendition(1, role: StickerRepresentationRow.stillRole, width: 1024, preferred: true),
    rendition(2, width: 320),
    rendition(3, role: StickerRepresentationRow.keyboardRole, width: 96),
  ]

  @Test("A size picks the smallest rendition at least that large, so a resize only shrinks")
  func sizePicksTheRendition() {
    let pick = { (size: Int?) in
      StickerInterface.representation(in: Self.genmojiShaped, role: nil, size: size)?.key
    }
    #expect(pick(64) == 3)
    #expect(pick(96) == 3)
    #expect(pick(170) == 2)
    #expect(pick(321) == 1)
    // Larger than anything stored: the largest there is, never an enlargement of a smaller.
    #expect(pick(1024) == 1)
    // No size: the preferred rendition, the full-size one.
    #expect(pick(nil) == 1)
  }

  @Test("A role names a rendition outright, and one the sticker lacks falls back")
  func roleOverridesSize() {
    let keyboard = StickerRepresentationRow.keyboardRole
    #expect(
      StickerInterface.representation(in: Self.genmojiShaped, role: keyboard, size: 1024)?.key
        == 3)
    // An emoji sticker: one rendition, no role.
    let emoji = [Self.rendition(7, width: 160, preferred: true)]
    #expect(StickerInterface.representation(in: emoji, role: keyboard, size: nil)?.key == 7)
    #expect(StickerInterface.representation(in: emoji, role: keyboard, size: 64)?.key == 7)
  }

  @Test("A rendition with no size, or no key, is not chosen over one that has them")
  func unmeasuredAndUnreadable() {
    let unmeasured = [
      Self.rendition(1, width: 0, preferred: true), Self.rendition(2, width: 128),
    ]
    #expect(StickerInterface.representation(in: unmeasured, role: nil, size: 64)?.key == 2)
    #expect(StickerInterface.representation(in: unmeasured, role: nil, size: nil)?.key == 1)

    let unkeyed = StickerRepresentationRow(
      identifier: "R9", role: "", uti: "public.heic", width: 64, height: 64, byteCount: 0,
      isPreferred: true)
    #expect(StickerInterface.representation(in: [unkeyed], role: nil, size: nil) == nil)
  }

  @Test("The tag names the rendition, size, format and conversion revision")
  func tagsNameWhatIsSent() throws {
    let sticker = Self.sticker(Self.genmojiShaped)
    let compatible = try #require(
      StickerInterface.imageSelection(of: sticker, role: nil, size: 170, format: .compatible))
    #expect(compatible.tag == "\(Self.stickerID)-R2-170-c\(StickerInterface.conversionRevision)")
    let original = try #require(
      StickerInterface.imageSelection(of: sticker, role: nil, size: 170, format: .original))
    #expect(original.tag == "\(Self.stickerID)-R2-original")
    #expect(
      StickerInterface.imageSelection(
        of: Self.sticker([]), role: nil, size: nil, format: .compatible) == nil)
  }

  @Test("Through the store: the size picks a rendition, and only its bytes are read")
  func throughTheStore() async throws {
    let still = try Self.makeImage(.tiff, edge: 256, alpha: true)
    let keyboard = try Self.makeImage(.tiff, edge: 48, alpha: true)
    let path = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-sticker-images-\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }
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
        arguments: [10, StickerRepresentationRow.stillRole, "public.tiff", 256, 256, 1, 0, still])
      try db.execute(
        sql: "INSERT INTO ZMANAGEDREPRESENTATION VALUES (?, 1, NULL, ?, ?, ?, ?, 0, ?, ?, ?)",
        arguments: [
          11, StickerRepresentationRow.keyboardRole, "public.tiff", 48, 48, 0, 1, keyboard,
        ])
    }
    try queue.close()
    let repository = try await StickerRepository.open(database: try ReadOnlyDatabase(path: path))
    let sticker = try #require(try await repository.sticker(identifier: Self.stickerID))

    // 40 fits inside the keyboard rendition, so the 48 is scaled down rather than the 256.
    let small = try #require(
      StickerInterface.imageSelection(of: sticker, role: nil, size: 40, format: .compatible))
    #expect(small.representation.key == 11)
    let thumbnail = try #require(try await StickerInterface.image(for: small, in: repository))
    #expect(thumbnail.contentType == "image/png")
    #expect(try Self.read(thumbnail.data).width == 40)

    // 128 does not, so it comes from the still.
    let large = try #require(
      StickerInterface.imageSelection(of: sticker, role: nil, size: 128, format: .compatible))
    #expect(large.representation.key == 10)
    let drawn = try #require(try await StickerInterface.image(for: large, in: repository))
    #expect(try Self.read(drawn.data).width == 128)

    // The stored bytes, for sending on.
    let sent = try #require(
      StickerInterface.imageSelection(of: sticker, role: nil, size: nil, format: .original))
    #expect(try await StickerInterface.image(for: sent, in: repository)?.data == still)
  }

  @Test("A size outside 1 to 1024 is refused")
  func sizeIsBounded() throws {
    #expect(try StickerInterface.validated(imageSize: nil) == nil)
    #expect(try StickerInterface.validated(imageSize: 1024) == 1024)
    #expect(throws: InterfaceError.self) { try StickerInterface.validated(imageSize: 1025) }
    #expect(throws: InterfaceError.self) { try StickerInterface.validated(imageSize: 0) }
  }

  @Test("Bytes ImageIO cannot read are sent as stored rather than refused")
  func unreadableIsSentAsStored() throws {
    let junk = Data("not an image".utf8)
    let image = StickerInterface.image(
      from: (junk, "public.heic"), format: .compatible, size: nil)
    #expect(image.data == junk)
    #expect(image.contentType == "image/heic")
  }

  @Test("An animation becomes a GIF, and one already playable is left alone")
  func animationsAreDecidedFromTraits() {
    let heics = ImageTraits(frameCount: 45, hasAlpha: true, container: "public.heics")
    #expect(StickerInterface.output(for: heics, mimeType: "image/heic-sequence", size: nil) == .gif)
    #expect(StickerInterface.output(for: heics, mimeType: "image/heic-sequence", size: 96) == .gif)

    let gif = ImageTraits(frameCount: 10, hasAlpha: true, container: UTType.gif.identifier)
    #expect(StickerInterface.output(for: gif, mimeType: "image/gif", size: nil) == nil)
    #expect(StickerInterface.output(for: gif, mimeType: "image/gif", size: 96) == .gif)

    #expect(StickerInterface.output(for: nil, mimeType: "image/heic", size: nil) == nil)
  }
}
