//  ImageRendition
//  An image file as bytes a reader that is not a BlueBubbles client can take: JPEG or PNG,
//  no longer on its long edge than asked, and no larger than asked.
//
//  For a caller that hands the picture itself to something with a size limit of its own (an
//  AI assistant, through the MCP server), not for the download route, which serves a file
//  and caches it. Nothing here is written to disk: the bytes are made, returned and dropped.
//
//  **Through ImageIO's thumbnail path, decoded at the target size.** A 12-megapixel HEIC
//  decoded whole is 48 MB of RGBA; decoded straight to a 1,568-pixel edge it is under 10 MB,
//  and ImageIO applies the EXIF orientation on the way (`ImageConverter.convert` says why
//  that flag is not optional). The decode happens once per edge, never per quality.
//
//  **Alpha keeps PNG; everything else is JPEG.** A sticker written as JPEG sits on a black
//  square, and a photo written as PNG is several times the bytes for nothing a reader sees.
//  An animated image becomes its first frame: the reader takes a still.
//
//  **A fixed ladder, not a search.** Each rung is an edge and a quality, tried in order
//  until one encodes under the byte limit. The first rung is the requested edge at a
//  quality a photo shows no loss at; the rest give up quality, then size. No rung fitting is
//  an answer (`tooLarge`), never an unbounded image.

import Foundation
import ImageIO
import UniformTypeIdentifiers

/// An image, encoded.
package struct ImageRendition: Sendable, Equatable {
  package let data: Data
  /// `image/jpeg` or `image/png`.
  package let mimeType: String
  package let width: Int
  package let height: Int

  package init(data: Data, mimeType: String, width: Int, height: Int) {
    self.data = data
    self.mimeType = mimeType
    self.width = width
    self.height = height
  }

  /// How large a rendition may be.
  package struct Bounds: Sendable, Equatable {
    /// The longest edge, in pixels. An image already smaller keeps its size.
    package let maximumEdge: Int
    /// The encoded size, in bytes.
    package let byteLimit: Int

    package init(maximumEdge: Int, byteLimit: Int) {
      self.maximumEdge = max(1, maximumEdge)
      self.byteLimit = max(1, byteLimit)
    }
  }

  /// What making one came to.
  package enum Outcome: Sendable, Equatable {
    case image(ImageRendition)
    /// ImageIO could not open or decode the file.
    case undecodable
    /// No rung of the ladder encoded under the byte limit.
    case tooLarge
  }

  /// The edges tried, as fractions of the requested one, and the JPEG quality at each.
  /// A PNG takes the edges and ignores the quality.
  static let ladder: [(edgeFraction: Double, quality: Double)] = [
    (1.0, 0.8), (1.0, 0.6), (0.65, 0.6), (0.5, 0.5), (0.33, 0.5),
  ]

  /// The image at `path`, within `bounds`. Synchronous and CPU-bound: call it off the
  /// cooperative pool (`AttachmentConversion.boundedImage(at:within:)` does).
  package static func make(fromFileAt path: String, within bounds: Bounds) -> Outcome {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
      CGImageSourceGetCount(source) > 0
    else { return .undecodable }
    let stored = ImageConverter.longestEdge(of: source)
    let ceiling = min(bounds.maximumEdge, stored)
    // The header's answer, as the download's format decision reads it (`MediaProbe`), so a
    // sticker is PNG here for the reason it is PNG there; the stored image's when the header
    // does not say, which is most files, an iPhone photo among them.
    let isTransparent =
      (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[
        kCGImagePropertyHasAlpha] as? Bool ?? storedImageHasAlpha(source)
    var decodedEdge = 0
    var image: CGImage?
    var encodedPNGEdge: Int?
    for rung in ladder {
      let edge = max(1, Int((Double(ceiling) * rung.edgeFraction).rounded()))
      if edge != decodedEdge {
        image = thumbnail(of: source, edge: edge)
        decodedEdge = edge
      }
      guard let image else { return .undecodable }
      let type: UTType = isTransparent ? .png : .jpeg
      // A PNG has no quality to give up, so a second rung at the same edge is the same bytes.
      if type == .png {
        if encodedPNGEdge == edge { continue }
        encodedPNGEdge = edge
      }
      guard let data = encode(image, as: type, quality: rung.quality) else {
        return .undecodable
      }
      if data.count <= bounds.byteLimit {
        return .image(
          ImageRendition(
            data: data, mimeType: type.preferredMIMEType ?? "image/jpeg", width: image.width,
            height: image.height))
      }
    }
    return .tooLarge
  }

  private static func thumbnail(of source: CGImageSource, edge: Int) -> CGImage? {
    CGImageSourceCreateThumbnailAtIndex(
      source, 0,
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: edge,
        kCGImageSourceCreateThumbnailWithTransform: true,
      ] as CFDictionary)
  }

  /// Whether the stored image has an alpha channel, for a header that does not say.
  ///
  /// Asked of the image at its stored size, which ImageIO does not decode until it is drawn
  /// and is never drawn here, so the answer costs no pixels. Never of a thumbnail: ImageIO
  /// hands one back with an alpha channel for an opaque HEIC, and every iPhone photo would
  /// come out as a PNG, shrunk to fit the byte limit.
  private static func storedImageHasAlpha(_ source: CGImageSource) -> Bool {
    guard
      let image = CGImageSourceCreateImageAtIndex(
        source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
    else { return false }
    return hasAlpha(image)
  }

  private static func hasAlpha(_ image: CGImage) -> Bool {
    switch image.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast: false
    default: true
    }
  }

  private static func encode(_ image: CGImage, as type: UTType, quality: Double) -> Data? {
    let output = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        output as CFMutableData, type.identifier as CFString, 1, nil)
    else { return nil }
    let properties: [CFString: Any] =
      type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: quality] : [:]
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return output as Data
  }
}
