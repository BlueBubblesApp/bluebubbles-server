//  ImageRenditionTests
//  An image made for a reader with a size limit: the edge it is held to, the format it comes
//  out in, and the byte limit's ladder, asserted on images generated here.

import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import BBMedia

@Suite("Image rendition")
struct ImageRenditionTests {

  /// An image of the given size in a directory of its own, with an alpha channel or without:
  /// a PNG unless `type` says otherwise.
  private func writeImage(
    width: Int, height: Int, alpha: Bool, as type: UTType = .png, in directory: URL
  ) throws -> String {
    let name = "source-\(UUID().uuidString).\(type.preferredFilenameExtension ?? "img")"
    let path = directory.appendingPathComponent(name).path
    let info: CGImageAlphaInfo = alpha ? .premultipliedLast : .noneSkipLast
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info.rawValue))
    context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: alpha ? 0.5 : 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
    let image = try #require(context.makeImage())
    let destination = try #require(
      CGImageDestinationCreateWithURL(
        URL(fileURLWithPath: path) as CFURL, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return path
  }

  private func withDirectory<T>(_ body: (URL) throws -> T) throws -> T {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-rendition-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try body(directory)
  }

  private func image(_ outcome: ImageRendition.Outcome) throws -> ImageRendition {
    guard case .image(let rendition) = outcome else {
      Issue.record("expected an image, got \(outcome)")
      throw CancellationError()
    }
    return rendition
  }

  @Test("A large opaque image is scaled to the edge and comes out as JPEG")
  func scaledToEdge() throws {
    try withDirectory { directory in
      let path = try writeImage(width: 2_000, height: 1_000, alpha: false, in: directory)
      let rendition = try image(
        ImageRendition.make(
          fromFileAt: path, within: .init(maximumEdge: 1_568, byteLimit: 1_048_576)))
      #expect(rendition.mimeType == "image/jpeg")
      #expect(rendition.width == 1_568)
      #expect(rendition.height == 784)
      #expect(rendition.data.count <= 1_048_576)
      // The bytes are the JPEG they claim to be.
      #expect(rendition.data.prefix(3) == Data([0xFF, 0xD8, 0xFF]))
    }
  }

  @Test("An image already inside the edge keeps its size")
  func smallImageIsNotEnlarged() throws {
    try withDirectory { directory in
      let path = try writeImage(width: 300, height: 200, alpha: false, in: directory)
      let rendition = try image(
        ImageRendition.make(
          fromFileAt: path, within: .init(maximumEdge: 1_568, byteLimit: 1_048_576)))
      #expect(rendition.width == 300)
      #expect(rendition.height == 200)
    }
  }

  @Test("An image with transparency stays PNG, so it does not land on a black square")
  func alphaStaysPNG() throws {
    try withDirectory { directory in
      let path = try writeImage(width: 400, height: 400, alpha: true, in: directory)
      let rendition = try image(
        ImageRendition.make(
          fromFileAt: path, within: .init(maximumEdge: 1_568, byteLimit: 1_048_576)))
      #expect(rendition.mimeType == "image/png")
      #expect(rendition.data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
    }
  }

  /// The format an iPhone photo is in. Its header does not say whether it has alpha, and the
  /// thumbnail ImageIO decodes from it has an alpha channel whether or not the photo does.
  @Test("An opaque HEIC comes out as JPEG, and one with transparency as PNG")
  func heicFollowsTheStoredImage() throws {
    try withDirectory { directory in
      let photo = try writeImage(width: 800, height: 600, alpha: false, as: .heic, in: directory)
      let opaque = try image(
        ImageRendition.make(
          fromFileAt: photo, within: .init(maximumEdge: 400, byteLimit: 1_048_576)))
      #expect(opaque.mimeType == "image/jpeg")
      #expect(opaque.width == 400)

      let sticker = try writeImage(width: 400, height: 400, alpha: true, as: .heic, in: directory)
      let transparent = try image(
        ImageRendition.make(
          fromFileAt: sticker, within: .init(maximumEdge: 400, byteLimit: 1_048_576)))
      #expect(transparent.mimeType == "image/png")
    }
  }

  @Test("A byte limit no rung meets is an answer, never an oversized image")
  func tooLarge() throws {
    try withDirectory { directory in
      let path = try writeImage(width: 1_000, height: 1_000, alpha: false, in: directory)
      let outcome = ImageRendition.make(
        fromFileAt: path, within: .init(maximumEdge: 1_568, byteLimit: 64))
      #expect(outcome == .tooLarge)
    }
  }

  @Test("A byte limit the first rung misses is met by a later one")
  func ladderShrinks() throws {
    try withDirectory { directory in
      let path = try writeImage(width: 1_600, height: 1_600, alpha: false, in: directory)
      let full = try image(
        ImageRendition.make(
          fromFileAt: path, within: .init(maximumEdge: 1_568, byteLimit: 1_048_576)))
      let limit = full.data.count - 1
      let smaller = try image(
        ImageRendition.make(
          fromFileAt: path, within: .init(maximumEdge: 1_568, byteLimit: limit)))
      #expect(smaller.data.count <= limit)
    }
  }

  @Test("A file that is not an image is undecodable, not a crash")
  func undecodable() throws {
    try withDirectory { directory in
      let path = directory.appendingPathComponent("not-an-image.png").path
      try Data("not an image".utf8).write(to: URL(fileURLWithPath: path))
      let outcome = ImageRendition.make(
        fromFileAt: path, within: .init(maximumEdge: 1_568, byteLimit: 1_048_576))
      #expect(outcome == .undecodable)
      let missing = ImageRendition.make(
        fromFileAt: directory.appendingPathComponent("absent.png").path,
        within: .init(maximumEdge: 1_568, byteLimit: 1_048_576))
      #expect(missing == .undecodable)
    }
  }
}
