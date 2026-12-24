//  UnarchiverReference
//  The readings the shipping decoders are held to, kept here because nothing ships them.
//
//  `NSUnarchiver` instantiates whatever class a typedstream names, and an `NSKeyedUnarchiver`
//  with secure coding off does the same for a keyed archive. Neither may read a message in
//  the server. They stay as the REFERENCE: `TypedStreamReaderTests` and
//  `TypedStreamCensusTests` decode the same bytes both ways and require one answer, which is
//  how the Swift reader is known to read what Apple's reader reads.

import BBTypedStreamShim
import Foundation

@testable import BBIMessageModel

extension AttributedBodyDecoder {

  /// The `NSUnarchiver` reading of a typedstream body, behind the shim's exception barrier.
  static func decodeWithUnarchiver(_ data: Data) throws -> AttributedBody {
    var error: NSError?
    guard let decoded = BBUnarchiveAttributedString(data, &error) else {
      throw AttributedBodyError.decodingFailed(reason: error?.localizedFailureReason ?? "unknown")
    }
    return AttributedBody(string: decoded.string, runs: runs(of: decoded))
  }

  /// The insecure keyed reading, which any class the process has loaded can satisfy.
  static func decodeKeyedInsecurely(_ data: Data) throws -> AttributedBody {
    let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
    unarchiver.requiresSecureCoding = false
    defer { unarchiver.finishDecoding() }
    let root = try unarchiver.decodeTopLevelObject(forKey: NSKeyedArchiveRootObjectKey)
    let attributed: NSAttributedString
    if let value = root as? NSAttributedString {
      attributed = value
    } else if let value = root as? String {
      attributed = NSAttributedString(string: value)
    } else {
      throw AttributedBodyError.decodingFailed(reason: "the root is not a string")
    }
    return AttributedBody(string: attributed.string, runs: runs(of: attributed))
  }
}
