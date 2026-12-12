//  AttachmentMetadata
//  What an attachment's FILE says about itself: its dimensions and duration, and the header
//  facts that decide what a download turns it into.
//
//  A leaf below both of its readers. The serializers report these numbers and the media
//  converters act on them, and the two must agree: a client is told the type it will be
//  handed. Held in BBSerialization, the converters would reach the chat.db readers, GRDB and
//  the typedstream shim to learn the dimensions of a file; held in BBMedia, everything that
//  serializes a message (the event bus, and the socket transport above it) would link the
//  upload store and the converters. Here, each links what it uses.
//
//  ## Where the numbers come from
//
//  The reference shells out to `mdls` and maps forty-odd `kMDItem…` keys into friendly names.
//  This reads the file directly (ImageIO for images, AVFoundation for audio and video), which
//  does not depend on Spotlight: `mdls` answers nothing for a file in a container Spotlight has
//  not reached, and returns stale values for one that changed. Reading the header is both
//  faster and correct. What the wire carries of it, and under which key, is
//  `AttachmentMetadata.json()` in BBSerialization.

import AVFoundation
import Foundation
import ImageIO

package struct AttachmentMetadata: Sendable, Equatable {
  package var height: Int?
  package var width: Int?
  /// File size. Serialized as `size` for an image and `bytes` for audio or video, matching
  /// the reference's per-type key maps.
  package var byteSize: Int?
  package var duration: Double?

  package enum Kind: Sendable, Equatable {
    case image
    case audio
    case video

    /// From a mime type's first segment. Nil for anything else, including no mime type: a
    /// CAF row has none and is recognized by UTI in `AttachmentMetadataReader.kind(of:)`.
    package init?(mimeType: String?) {
      guard let mimeType else { return nil }
      if mimeType.hasPrefix("image") {
        self = .image
      } else if mimeType.hasPrefix("audio") {
        self = .audio
      } else if mimeType.hasPrefix("video") {
        self = .video
      } else {
        return nil
      }
    }
  }
  package var kind: Kind

  /// What the header says about an image, for `AttachmentDelivery`. **Never on the wire**:
  /// `json()` does not emit it. Read in the same pass as the dimensions, so deciding what a
  /// HEIC becomes costs no second open.
  package var imageTraits: ImageTraits?

  package init(
    kind: Kind, height: Int? = nil, width: Int? = nil, byteSize: Int? = nil,
    duration: Double? = nil
  ) {
    self.kind = kind
    self.height = height
    self.width = width
    self.byteSize = byteSize
    self.duration = duration
  }

  /// Nothing was readable. Distinct from "not a medium we read", which produces no metadata
  /// object at all; see `AttachmentSerializer`.
  package var isEmpty: Bool {
    height == nil && width == nil && byteSize == nil && duration == nil
  }
}

/// What `AttachmentDelivery` needs to know about an image before choosing its output.
///
/// Read from the header, never from the extension or the recorded mime type: a sticker is
/// `image/heic` with an alpha channel and a photo is `image/heic` without one, and the only
/// thing that tells them apart is the file.
package struct ImageTraits: Sendable, Equatable {
  package let frameCount: Int
  package let hasAlpha: Bool
  /// The container's uniform type identifier, as ImageIO identifies it from the bytes.
  package let container: String

  package init(frameCount: Int, hasAlpha: Bool, container: String) {
    self.frameCount = frameCount
    self.hasAlpha = hasAlpha
    self.container = container
  }

  /// More than one frame in a container that PLAYS them. A multi-page TIFF has more than one
  /// image too and is pages, not an animation, which is why this consults
  /// `AttachmentDelivery.animatedContainers` rather than counting.
  package var isAnimated: Bool {
    frameCount > 1 && AttachmentDelivery.animatedContainers.contains(container)
  }
}

/// The header reads, for a caller with a path or bytes and no chat.db row.
///
/// The one derivation of what a file is: `AttachmentMetadataReader` reads a row's file through
/// these, and the download and the sticker routes ask the same functions about a path or a
/// blob, so the type a serializer reports and the bytes a conversion writes cannot disagree.
package enum MediaProbe {

  /// The header facts of the image at `url`, or nil for a file ImageIO cannot open.
  package static func imageTraits(at url: URL) -> ImageTraits? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    else { return nil }
    return traits(of: source, properties: properties)
  }

  /// `imageTraits(at:)` for bytes already in memory: a sticker is a blob in the sticker store,
  /// not a file.
  package static func imageTraits(of data: Data) -> ImageTraits? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    else { return nil }
    return traits(of: source, properties: properties)
  }

  private static func traits(of source: CGImageSource, properties: [CFString: Any]) -> ImageTraits {
    ImageTraits(
      frameCount: CGImageSourceGetCount(source),
      hasAlpha: properties[kCGImagePropertyHasAlpha] as? Bool ?? false,
      container: (CGImageSourceGetType(source) as String?) ?? "")
  }

  /// The image header only. `CGImageSourceCopyPropertiesAtIndex` does not decode pixels, so
  /// this costs a read of the first few hundred bytes rather than of the whole file.
  package static func readImage(at url: URL, into metadata: inout AttachmentMetadata) {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
        as? [CFString: Any]
    else { return }
    metadata.height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
    metadata.width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
    metadata.imageTraits = traits(of: source, properties: properties)
  }

  /// An audio or video file's duration, and a video's presented size.
  package static func readAsset(at url: URL, into metadata: inout AttachmentMetadata) async {
    let asset = AVURLAsset(url: url)
    // A load that fails leaves its field nil, which the wire omits: these numbers lay out a
    // client's cell and are never the content, so a file AVFoundation cannot read is reported
    // by its missing keys rather than by an error.
    if let seconds = try? await asset.load(.duration).seconds, seconds.isFinite {
      metadata.duration = seconds
    }
    guard
      let track = try? await asset.loadTracks(withMediaType: .video).first,
      let size = try? await track.load(.naturalSize)
    else { return }
    // The presented size, not the stored one: a video recorded in portrait is stored
    // landscape with a rotation transform, and a client laying out the un-transformed
    // dimensions renders it sideways.
    let transformed = size.applying((try? await track.load(.preferredTransform)) ?? .identity)
    metadata.height = Int(abs(transformed.height).rounded())
    metadata.width = Int(abs(transformed.width).rounded())
  }
}
