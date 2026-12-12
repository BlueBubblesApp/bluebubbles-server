//  MediaConversion
//  Image and audio conversion without subprocesses.
//
//  In-process rather than `sips`, `afconvert` and `mdls`: each of those spawns a process,
//  writes through a temporary file, and reports failure as unparsed text on stderr.
//
//  There is a second reason beyond tidiness: these run on the attachment path, which is the
//  hot path for a chat full of photos. A fork+exec per attachment is a real cost, and doing
//  it in-process removes both that and the temporary files it needed.
//
//  See `.claude/docs/performance.md`.

import AVFoundation
import BBCore
import CoreServices
import Foundation
import ImageIO
import Logging
import UniformTypeIdentifiers

package enum MediaConversionError: BBError, Equatable {
  case unreadableSource(path: String)
  case unsupportedFormat(String)
  case conversionFailed(reason: String)
}

// MARK: - Images

package enum ImageConverter {

  /// Converts an image, optionally downscaling.
  ///
  /// **Always through ImageIO's thumbnail path, even with no `maximumDimension`.** A branch
  /// that calls `CGImageSourceCreateImageAtIndex` for that case is a full-resolution decode,
  /// and it is the COMMON case — it is what `GET /attachment/:guid/download` with no
  /// `width`/`height` takes, on an iPhone photo, which is the most frequent attachment
  /// request in the product. A
  /// 12&nbsp;MP HEIC is 4032×3024×4 = 48.8&nbsp;MB of RGBA for a ~2&nbsp;MB file, held live
  /// while `CGImageDestinationFinalize` encodes the JPEG beside it.
  ///
  /// When no ceiling is asked for, the image's own longest edge is used as the ceiling. Same
  /// pixels out — the thumbnail is the full image at its own size — but ImageIO is free to
  /// subsample instead of materializing the whole bitmap, and there is an explicit bound
  /// rather than none. The size comes from the header via `CGImageSourceCopyPropertiesAtIndex`
  /// and costs nothing.
  ///
  /// - Parameter maximumDimension: Longest edge. Preserves aspect ratio. Applied via
  ///   ImageIO's thumbnail path, which decodes at the target size rather than decoding the
  ///   full image and then shrinking it: the difference is large for a modern phone photo.
  package static func convert(
    source: String,
    destination: String,
    to type: UTType = .jpeg,
    quality: Double = 0.85,
    maximumDimension: Int? = nil
  ) throws {
    guard
      let imageSource = CGImageSourceCreateWithURL(
        URL(fileURLWithPath: source) as CFURL, nil
      )
    else {
      throw MediaConversionError.unreadableSource(path: source)
    }

    // The ceiling the caller asked for, or the image's own longest edge. Never nil, which is
    // the whole change: there is no unbounded branch any more.
    let edge = maximumDimension ?? Self.longestEdge(of: imageSource)
    let image: CGImage? =
      CGImageSourceCreateThumbnailAtIndex(
        imageSource, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceThumbnailMaxPixelSize: edge,
          // Without this an image with an EXIF orientation flag comes out rotated,
          // which is the classic "why is my photo sideways" bug.
          kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary)

    guard let image else {
      throw MediaConversionError.conversionFailed(reason: "the image could not be decoded")
    }
    guard
      let imageDestination = CGImageDestinationCreateWithURL(
        URL(fileURLWithPath: destination) as CFURL, type.identifier as CFString, 1, nil
      )
    else {
      throw MediaConversionError.unsupportedFormat(type.identifier)
    }

    CGImageDestinationAddImage(
      imageDestination, image,
      [
        kCGImageDestinationLossyCompressionQuality: quality
      ] as CFDictionary)

    guard CGImageDestinationFinalize(imageDestination) else {
      throw MediaConversionError.conversionFailed(reason: "the image could not be written")
    }
  }

  /// `convert`, from bytes in memory to bytes in memory, with the size of what came out.
  ///
  /// For an image that is already in hand rather than on disk: a Genmoji rendition is a blob
  /// in the sticker store, and writing it to a temporary file to read it straight back would
  /// cost a file and a cleanup for nothing. The same thumbnail path and the same bound as the
  /// file form, for the reason that one gives. Transparency is kept when the destination type
  /// has an alpha channel, which is why a Genmoji is asked for as PNG rather than JPEG.
  package static func convert(
    data: Data, to type: UTType = .png, maximumDimension: Int? = nil
  ) throws -> (data: Data, width: Int, height: Int) {
    guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil) else {
      throw MediaConversionError.conversionFailed(reason: "the image could not be read")
    }
    let edge = maximumDimension ?? Self.longestEdge(of: imageSource)
    guard
      let image = CGImageSourceCreateThumbnailAtIndex(
        imageSource, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceThumbnailMaxPixelSize: edge,
          kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary)
    else {
      throw MediaConversionError.conversionFailed(reason: "the image could not be decoded")
    }
    let output = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        output as CFMutableData, type.identifier as CFString, 1, nil)
    else {
      throw MediaConversionError.unsupportedFormat(type.identifier)
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
      throw MediaConversionError.conversionFailed(reason: "the image could not be written")
    }
    return (output as Data, image.width, image.height)
  }

  /// The longest stored edge of an already-open source, from its header.
  ///
  /// Separate from `dimensions(of:)` because that one takes a path and opens its own source;
  /// `convert` already holds one, and re-reading the file to ask its size would be a second
  /// open per conversion.
  ///
  /// Falls back to a generous ceiling rather than to "no ceiling" when the header cannot be
  /// read: an image whose size ImageIO will not report is exactly the one not to hand an
  /// unbounded decode. 16384 is above any camera this will meet and still a bound.
  static func longestEdge(of source: CGImageSource) -> Int {
    guard
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int
    else { return 16384 }
    return max(width, height, 1)
  }

  /// Pixel dimensions without decoding the image.
  ///
  /// Reads the header only, rather than spawning `mdls` and parsing its output, so it costs
  /// the same for a 50MB photo as for a thumbnail.
  package static func dimensions(of path: String) -> (width: Int, height: Int)? {
    guard
      let source = CGImageSourceCreateWithURL(
        URL(fileURLWithPath: path) as CFURL, nil
      ),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int
    else { return nil }

    // EXIF orientations 5–8 mean the stored pixels are rotated 90°, so the displayed
    // dimensions are swapped. Reporting the raw values gives a portrait photo landscape
    // dimensions, and clients lay it out wrongly.
    let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
    return (5...8).contains(orientation) ? (height, width) : (width, height)
  }

  // MARK: Animation

  /// Which file becomes a GIF is decided upstream, by `AttachmentDelivery` from the
  /// `ImageTraits` the metadata reader takes off the header; this only performs it.
  /// Re-encodes an animated image as an animated GIF: every frame, with its timing.
  ///
  /// GIF rather than APNG or WebP because it is the one animated format both ends handle:
  /// ImageIO writes GIF and APNG and has no WebP encoder, and the clients play GIF and WebP
  /// and draw frame 0 of an APNG. It costs 256 colors and one-bit alpha, which shows on a
  /// sticker's soft edge, and it is still a sticker that moves.
  ///
  /// Frames go through the same thumbnail path as `convert`, one at a time, so what is
  /// resident is one frame at the output size plus the encoded output, never the sequence.
  ///
  /// The loop count written is always "forever". Messages loops a sticker regardless of what
  /// the container says, and the HEICS files it writes carry a loop count of 1, which copied
  /// across would play once and freeze on the last frame.
  package static func convertAnimated(
    source: String,
    destination: String,
    maximumDimension: Int? = nil
  ) throws {
    guard
      let imageSource = CGImageSourceCreateWithURL(URL(fileURLWithPath: source) as CFURL, nil)
    else {
      throw MediaConversionError.unreadableSource(path: source)
    }
    let frameCount = try Self.frameCount(of: imageSource)
    guard
      let imageDestination = CGImageDestinationCreateWithURL(
        URL(fileURLWithPath: destination) as CFURL, UTType.gif.identifier as CFString,
        frameCount, nil)
    else {
      throw MediaConversionError.unsupportedFormat(UTType.gif.identifier)
    }
    _ = try writeAnimation(
      from: imageSource, frameCount: frameCount, into: imageDestination,
      edge: maximumDimension ?? Self.longestEdge(of: imageSource))
  }

  /// `convertAnimated`, from bytes in memory to bytes in memory, with the size of the frames
  /// that came out.
  ///
  /// For an animation already in hand rather than on disk: an animated sticker is a blob in
  /// the sticker store, the case `convert(data:to:maximumDimension:)` serves for a still.
  package static func convertAnimated(
    data: Data, maximumDimension: Int? = nil
  ) throws -> (data: Data, width: Int, height: Int) {
    guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil) else {
      throw MediaConversionError.conversionFailed(reason: "the image could not be read")
    }
    let frameCount = try Self.frameCount(of: imageSource)
    let output = NSMutableData()
    guard
      let imageDestination = CGImageDestinationCreateWithData(
        output as CFMutableData, UTType.gif.identifier as CFString, frameCount, nil)
    else {
      throw MediaConversionError.unsupportedFormat(UTType.gif.identifier)
    }
    let size = try writeAnimation(
      from: imageSource, frameCount: frameCount, into: imageDestination,
      edge: maximumDimension ?? Self.longestEdge(of: imageSource))
    return (output as Data, size.width, size.height)
  }

  private static func frameCount(of source: CGImageSource) throws -> Int {
    let frameCount = CGImageSourceGetCount(source)
    guard frameCount > 0 else {
      throw MediaConversionError.conversionFailed(reason: "the image has no frames")
    }
    return frameCount
  }

  /// The frame loop both forms of `convertAnimated` share. Answers with the size of the first
  /// frame written.
  private static func writeAnimation(
    from imageSource: CGImageSource, frameCount: Int, into imageDestination: CGImageDestination,
    edge: Int
  ) throws -> (width: Int, height: Int) {
    CGImageDestinationSetProperties(
      imageDestination,
      [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)

    var size = (width: 0, height: 0)
    for index in 0..<frameCount {
      guard
        let frame = CGImageSourceCreateThumbnailAtIndex(
          imageSource, index,
          [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceCreateThumbnailWithTransform: true,
          ] as CFDictionary)
      else {
        throw MediaConversionError.conversionFailed(
          reason: "frame \(index) of \(frameCount) could not be decoded")
      }
      if index == 0 { size = (frame.width, frame.height) }
      let delay = Self.frameDelay(of: imageSource, at: index)
      CGImageDestinationAddImage(
        imageDestination, frame,
        [
          kCGImagePropertyGIFDictionary: [
            kCGImagePropertyGIFUnclampedDelayTime: delay,
            kCGImagePropertyGIFDelayTime: delay,
          ]
        ] as CFDictionary)
    }

    guard CGImageDestinationFinalize(imageDestination) else {
      throw MediaConversionError.conversionFailed(reason: "the animation could not be written")
    }
    return size
  }

  /// A frame's display time in seconds, from whichever container dictionary carries it.
  ///
  /// Each container keeps its timing under its own key. The unclamped value is preferred
  /// where it exists because the clamped one has already been rounded up to what an old
  /// browser would play. A frame with no timing gets a tenth of a second, which is the clamp
  /// most players apply to anything shorter anyway.
  static func frameDelay(of source: CGImageSource, at index: Int) -> Double {
    guard
      let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
    else { return 0.1 }
    let containers: [(dictionary: CFString, unclamped: CFString, clamped: CFString)] = [
      (
        kCGImagePropertyHEICSDictionary, kCGImagePropertyHEICSUnclampedDelayTime,
        kCGImagePropertyHEICSDelayTime
      ),
      (
        kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime,
        kCGImagePropertyGIFDelayTime
      ),
      (
        kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime,
        kCGImagePropertyAPNGDelayTime
      ),
      (
        kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime,
        kCGImagePropertyWebPDelayTime
      ),
    ]
    for container in containers {
      guard let frame = properties[container.dictionary] as? [CFString: Any] else { continue }
      if let delay = (frame[container.unclamped] ?? frame[container.clamped]) as? Double,
        delay > 0
      {
        return delay
      }
    }
    return 0.1
  }
}

// MARK: - Audio

package enum AudioConverter {

  /// Converts audio between formats.
  ///
  /// iMessage voice notes arrive as CAF, which most clients cannot
  /// play, so this is on the path for every voice message.
  package static func convert(
    source: String,
    destination: String,
    to fileType: AVFileType = .m4a,
    preset: String = AVAssetExportPresetAppleM4A
  ) async throws {
    let asset = AVURLAsset(url: URL(fileURLWithPath: source))
    guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
      throw MediaConversionError.unsupportedFormat(preset)
    }

    // Overwritten rather than appended to: the exporter refuses to write over an
    // existing file, and a stale one from an interrupted run would otherwise wedge the
    // conversion permanently.
    try? FileManager.default.removeItem(atPath: destination)

    do {
      try await session.export(to: URL(fileURLWithPath: destination), as: fileType)
    } catch {
      throw MediaConversionError.conversionFailed(reason: String(describing: error))
    }
  }

  /// Duration in seconds, for attachment metadata.
  package static func duration(of path: String) async -> Double? {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard let duration = try? await asset.load(.duration) else { return nil }
    let seconds = CMTimeGetSeconds(duration)
    return seconds.isFinite ? seconds : nil
  }
}

extension MediaConversionError {
  package var code: String {
    switch self {
    case .unreadableSource: "media.unreadable_source"
    case .unsupportedFormat: "media.unsupported_format"
    case .conversionFailed: "media.conversion_failed"
    }
  }

  package var domain: Subsystem { .media }

  package var title: String { "Could not convert an attachment" }

  package var body: String {
    switch self {
    case .unreadableSource(let path): "The attachment at \(path) could not be read."
    case .unsupportedFormat(let format): "\(format) is not a format this server converts."
    case .conversionFailed(let reason): reason
    }
  }
}
