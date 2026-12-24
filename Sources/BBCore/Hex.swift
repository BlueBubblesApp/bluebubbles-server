//  Hex
//  Bytes as hexadecimal, in one place.

import Foundation

extension Sequence where Element == UInt8 {
  /// Two hexadecimal digits per byte, lowercase unless asked otherwise. What a digest, a
  /// fingerprint or a random token is written as.
  package func hexString(_ letters: HexLetters = .lowercase) -> String {
    let digits = Array(letters == .uppercase ? "0123456789ABCDEF" : "0123456789abcdef")
    var result = ""
    result.reserveCapacity(underestimatedCount * 2)
    for byte in self {
      result.append(digits[Int(byte >> 4)])
      result.append(digits[Int(byte & 0x0F)])
    }
    return result
  }
}

/// Which case `hexString(_:)` writes the digits above nine in.
package enum HexLetters: Sendable, Equatable {
  case lowercase
  case uppercase
}
