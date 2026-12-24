//  ImageEncoding
//  Whether ImageIO on this Mac can write a container, answered by writing one.
//
//  Reading a HEIC or a HEICS is universal; writing one needs an HEVC encoder, and a virtual
//  machine lists the container among the ones it writes and then fails to finish the file. So
//  the list decides nothing, and a test that needs the container asks here.

import CoreGraphics
import Foundation
import ImageIO

enum ImageEncoding {

  /// Whether a small image with transparency can be written as `container`, as two frames for
  /// a sequence: a Mac that writes a still HEIC may still not write a HEICS.
  static func canWrite(_ container: String) -> Bool {
    guard
      let destination = CGImageDestinationCreateWithData(
        NSMutableData() as CFMutableData, container as CFString, frameCount(container), nil),
      let context = CGContext(
        data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return false }
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 32, height: 64))
    guard let image = context.makeImage() else { return false }
    for _ in 0..<frameCount(container) { CGImageDestinationAddImage(destination, image, nil) }
    return CGImageDestinationFinalize(destination)
  }

  private static func frameCount(_ container: String) -> Int {
    container == "public.heics" ? 2 : 1
  }
}
