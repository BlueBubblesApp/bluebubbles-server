//  StickerInterface+Images
//  A sticker's image at the size a client asks for, in a form every client can decode.
//
//  The store keeps HEIC: a sticker's full-size `still`, the only rendition an emoji or Memoji
//  sticker has, and every rendition of a Genmoji, whose `keyboard` thumbnail is a 96-pixel HEIC.
//  Android decodes HEIC through the platform's own HEVC decoder, and on some devices that
//  decoder corrupts the process's memory on exactly these small images with alpha. The app
//  then crashes somewhere unrelated, seconds later. So the route converts by default, as the
//  attachment download and the Genmoji library already do. A client asks for the stored bytes
//  (`format=original`) only to send them on as they are.
//
//  A client names the SIZE it will draw, not a rendition. Which renditions a sticker has, and
//  how large each is, is Apple's to change: a Genmoji's `keyboard` is 96 pixels, a sticker
//  Messages made has a `keyboard` PNG of its own size, and an emoji sticker has one rendition
//  with no role. So `size` picks the smallest rendition at least that large and scales it down,
//  the rule the Genmoji library follows, and a resize only ever shrinks. `role` remains for a
//  client that wants one rendition by name.
//
//  The output is decided from what is IN the bytes, through the same rules the attachment
//  download follows (`AttachmentDelivery`): an animation becomes a GIF, a still with alpha a
//  PNG, and a still without one a JPEG. A type every client already opens is sent as stored
//  unless it has to be scaled. Bytes ImageIO cannot read, or cannot convert, are sent as stored
//  too: refusing to send them would turn a decoding problem into a missing sticker.
//
//  Which rendition answers, and in what form, is decided from the metadata BEFORE any bytes are
//  read (`imageSelection(of:role:size:format:)`), so a client whose cached copy is current is
//  answered from the metadata alone.

import BBCore
import BBIMessage
import BBMedia
import BBMediaFacts
import BBSerialization
import Foundation
import Logging
import UniformTypeIdentifiers

extension StickerInterface {

  /// What `GET sticker/:id/image` serves.
  package enum ImageFormat: String, Sendable, CaseIterable {
    /// Converted to a format every client decodes, from what the bytes are, and scaled to the
    /// asked size. The default.
    case compatible
    /// The chosen rendition's own bytes, at its own size.
    case original
  }

  /// The largest `size` a request may name. The same bound the Genmoji library has, and above
  /// any rendition the store has been seen to keep.
  package static let maximumImageSize = 1024

  /// Bumped whenever a change to the conversion would send different bytes for the same
  /// request: a new ceiling, a new output format. It is part of every tag, so a client's
  /// copy from before the change stops matching instead of being kept for a year.
  static let conversionRevision = 1

  /// Which rendition a request is answered from, and how.
  package struct ImageSelection: Sendable, Equatable {
    package let sticker: StickerRow
    package let representation: StickerRepresentationRow
    /// The longest edge asked for, nil for the rendition's own size.
    package let size: Int?
    package let format: ImageFormat

    /// Names the bytes this selection produces: the same rendition, size and format always
    /// produce the same image. The sticker's identifier leads, so a rendition with no
    /// identifier of its own cannot give two stickers the same tag.
    package var tag: String {
      let rendition =
        representation.identifier.isEmpty
        ? "k\(representation.key.map(String.init) ?? "")" : representation.identifier
      switch format {
      case .original: return "\(sticker.identifier)-\(rendition)-original"
      case .compatible:
        return "\(sticker.identifier)-\(rendition)-\(size ?? 0)-c\(conversionRevision)"
      }
    }
  }

  /// An image ready to send.
  package struct Image: Sendable, Equatable {
    package let data: Data
    package let contentType: String

    package init(data: Data, contentType: String) {
      self.data = data
      self.contentType = contentType
    }
  }

  private static let imageLogger = Logger(label: "bluebubbles.interface.sticker.image")

  // MARK: - Choosing

  /// `size` checked against `maximumImageSize`. Nil stays nil: the rendition's own size.
  package static func validated(imageSize size: Int?) throws -> Int? {
    guard let size else { return nil }
    guard (1...maximumImageSize).contains(size) else {
      throw InterfaceError.invalidRequest(
        "`size` must be between 1 and \(maximumImageSize) pixels")
    }
    return size
  }

  /// Which of `sticker`'s renditions answers, from the metadata alone. Nil when it has none
  /// that can be read.
  ///
  /// - Parameters:
  ///   - role: a store role string. A rendition with that role wins; a role the sticker does
  ///     not have falls back to the choice below rather than 404ing.
  ///   - size: the longest edge wanted. Picks the smallest rendition at least that large, or
  ///     the largest there is; nil picks the preferred rendition, which is the full-size one.
  package static func imageSelection(
    of sticker: StickerRow, role: String?, size: Int?, format: ImageFormat
  ) -> ImageSelection? {
    guard
      let representation = Self.representation(
        in: sticker.representations, role: role, size: size)
    else { return nil }
    return ImageSelection(
      sticker: sticker, representation: representation, size: size, format: format)
  }

  static func representation(
    in representations: [StickerRepresentationRow], role: String?, size: Int?
  ) -> StickerRepresentationRow? {
    let readable = representations.filter { $0.key != nil }
    if let role, let named = readable.first(where: { $0.role == role }) { return named }
    let preferred = readable.first { $0.isPreferred } ?? readable.first
    guard let size else { return preferred }

    // Smallest-at-least rather than nearest, so a resize only ever shrinks: a 170 served from
    // a 96 would be blurred. Equal sizes keep the store's order, which lists the preferred
    // rendition first. A rendition the store gave no size cannot be compared, and is the
    // answer only when nothing else is.
    let measured = readable.enumerated()
      .filter { Self.longestEdge($0.element) > 0 }
      .sorted {
        (Self.longestEdge($0.element), $0.offset) < (Self.longestEdge($1.element), $1.offset)
      }
      .map(\.element)
    return measured.first { Self.longestEdge($0) >= Double(size) } ?? measured.last ?? preferred
  }

  private static func longestEdge(_ representation: StickerRepresentationRow) -> Double {
    max(representation.width, representation.height)
  }

  // MARK: - Producing

  /// The bytes of `selection`, read from `repository` and converted where it asks. Nil when
  /// the store no longer holds them.
  package static func image(
    for selection: ImageSelection, in repository: StickerRepository
  ) async throws -> Image? {
    guard let key = selection.representation.key,
      let stored = try await repository.representationBytes(key: key)
    else { return nil }
    // A size the rendition already fits is no resize at all, so a PNG that fits is sent as
    // stored rather than re-encoded at its own size.
    let edge = longestEdge(selection.representation)
    let scale = selection.size.flatMap { edge > 0 && Double($0) >= edge ? nil : $0 }
    guard selection.format == .compatible else {
      return image(from: stored, format: selection.format, size: scale)
    }
    return try await AttachmentConversion.runGated {
      Self.image(from: stored, format: selection.format, size: scale)
    }
  }

  /// The stored bytes of a rendition (`uti` is the store's, or what the bytes say they are) in
  /// `format`, scaled so the longest edge is at most `size`.
  ///
  /// A `size` above the image's own is not an enlargement: the image comes back at its own
  /// size. An animation with no `size` is bounded by the attachment download's ceiling, for the
  /// reason `AttachmentConversion.animatedEdgeCeiling` gives. `original` ignores `size` here,
  /// because it has already chosen the rendition.
  static func image(
    from stored: (data: Data, uti: String), format: ImageFormat, size: Int?
  ) -> Image {
    let mimeType = FileTypes.mimeType(forIdentifier: stored.uti)
    let original = Image(data: stored.data, contentType: mimeType)
    guard format == .compatible,
      let output = Self.output(
        for: MediaProbe.imageTraits(of: stored.data), mimeType: mimeType,
        size: size)
    else { return original }
    do {
      switch output {
      case .gif:
        let converted = try ImageConverter.convertAnimated(
          data: stored.data,
          maximumDimension: size ?? AttachmentConversion.animatedEdgeCeiling)
        return Image(data: converted.data, contentType: output.mimeType)
      case .png, .jpeg:
        let converted = try ImageConverter.convert(
          data: stored.data, to: output == .png ? .png : .jpeg, maximumDimension: size)
        return Image(data: converted.data, contentType: output.mimeType)
      case .m4a:
        return original
      }
    } catch {
      imageLogger.warning(
        "serving a sticker image as stored: it could not be converted",
        metadata: ["mimeType": "\(mimeType)", "error": "\(error)"])
      return original
    }
  }

  /// The format `image(from:format:size:)` converts to, or nil to send the bytes as stored.
  ///
  /// Nil traits means ImageIO could not read the bytes, and a conversion would fail too.
  static func output(
    for traits: ImageTraits?, mimeType: String, size: Int?
  ) -> AttachmentDelivery.Format? {
    guard let traits else { return nil }
    if size == nil, AttachmentDelivery.widelySupportedImageTypes.contains(mimeType) { return nil }
    if traits.isAnimated { return .gif }
    return AttachmentDelivery.resizeFormat(mimeType: mimeType, traits: traits)
  }
}
