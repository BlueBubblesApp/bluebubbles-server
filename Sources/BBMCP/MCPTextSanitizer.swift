//  MCPTextSanitizer
//  What is taken out of text other people wrote before a model reads it.
//
//  Every string a read tool returns from a conversation was written by someone other than
//  the person whose assistant is reading it, and some of it will be written to steer that
//  assistant. The visible words are theirs and are never rewritten. What is removed is what
//  a person looking at the message in Messages could not have seen, because that is where an
//  instruction can ride past the one reader who would have objected:
//
//  - **The Unicode tag block** (U+E0000 to U+E007F), which spells ASCII invisibly. Kept
//    inside a flag sequence, the one place it is part of something drawn.
//  - **The supplementary variation selectors** (U+E0100 to U+E01EF), 240 code points that
//    render as nothing and can carry a byte each.
//  - **Bidirectional overrides and isolates** (U+202A to U+202E, U+2066 to U+2069), which
//    make text read in an order other than the one it is stored in.
//  - **Zero-width characters.** The space, the word joiner, the byte-order mark and the
//    invisible operators always. The joiner and non-joiner are kept only where they do
//    something a reader sees: inside an emoji sequence, or directly after a letter or mark
//    of a script that shapes with them. A run of them, or one after ASCII, is removed.
//
//  It works a grapheme at a time, because whether a joiner belongs is a property of the
//  cluster it sits in. It is not a defense on its own: the framing line and the structured
//  result do the rest (see `MCPReadTools`).

import Foundation

package enum MCPTextSanitizer {

  /// The most characters of one message a tool returns.
  package static let messageLimit = 4_000
  /// The most characters of a chat's last-message preview.
  package static let previewLimit = 200

  /// `text` without what a reader of the message could not have seen.
  package static func clean(_ text: String) -> String {
    var scalars = String.UnicodeScalarView()
    for character in text {
      let cluster = character.unicodeScalars
      let isFlagSequence = cluster.first?.value == 0x1F3F4
      let isEmoji = cluster.contains { scalar in
        scalar.properties.isEmojiPresentation
          || (scalar.properties.isEmoji && scalar.value > 0xFF)
      }
      var previous: Unicode.Scalar?
      for scalar in cluster {
        guard keeps(scalar, after: previous, isFlagSequence: isFlagSequence, isEmoji: isEmoji)
        else { continue }
        scalars.append(scalar)
        previous = scalar
      }
    }
    return String(scalars)
  }

  /// `text` cleaned and cut to `limit` characters, and whether anything was cut.
  package static func bounded(_ text: String, limit: Int) -> (text: String, truncated: Bool) {
    let cleaned = clean(text)
    guard cleaned.count > limit else { return (cleaned, false) }
    return (String(cleaned.prefix(limit)) + "…", true)
  }

  private static func keeps(
    _ scalar: Unicode.Scalar, after previous: Unicode.Scalar?, isFlagSequence: Bool, isEmoji: Bool
  ) -> Bool {
    switch scalar.value {
    case 0xE0000...0xE007F:
      return isFlagSequence
    case 0xE0100...0xE01EF:
      return false
    case 0x202A...0x202E, 0x2066...0x2069:
      return false
    case 0x200B, 0x2060...0x2064, 0xFEFF, 0x180E:
      return false
    case 0x200C, 0x200D:
      if isEmoji { return true }
      guard let previous, previous.value > 0x7F else { return false }
      switch previous.properties.generalCategory {
      case .nonspacingMark, .spacingMark, .enclosingMark: return true
      default: return previous.properties.isAlphabetic
      }
    default:
      return true
    }
  }
}
