//  MCPTextSanitizer
//  What is taken out of text other people wrote before a model reads it, and out of text a
//  model writes before it is sent (`MCPSendTools.messageText(_:)`).
//
//  Every string a read tool returns from a conversation was written by someone other than
//  the person whose assistant is reading it, and some of it will be written to steer that
//  assistant. The visible words are theirs and are never rewritten. What is removed is what
//  a person looking at the message in Messages could not have seen, because that is where an
//  instruction can ride past the one reader who would have objected.
//
//  **Everything that draws nothing goes, and what stays is named.** Unicode's own property for
//  "ignore this if you cannot draw it" decides, not a list of the characters known to be abused:
//  a list lets through whichever invisible character it did not think of. That covers the tag
//  block, which spells ASCII invisibly, every variation selector, zero-width characters,
//  bidirectional marks and overrides, the soft hyphen and the blank Hangul letters. Control
//  characters go too, other than tabs and line breaks. Kept, one at a time and only where they
//  change what is drawn:
//
//  - **An emoji or text presentation selector** (U+FE0F, U+FE0E) directly after an emoji.
//  - **A zero-width joiner between two emoji**, which makes them one picture.
//  - **A joiner or non-joiner after a letter or mark of a script that shapes with them**, such
//    as Persian or Hindi.
//  - **The tags of a flag that is drawn**: England, Scotland and Wales, whole. Any other tags
//    after a black flag are hidden text.
//
//  A selector that only picks between two drawings of one character (a kanji variant, a
//  Mongolian letter form) is removed: the word stays the same, and there are enough of them to
//  carry a byte each. This is not a defense on its own: the framing line and the structured
//  result do the rest (see `MCPReadTools`).

import Foundation

package enum MCPTextSanitizer {

  /// The most characters of one message a tool returns.
  package static let messageLimit = 4_000
  /// The most characters of a chat's last-message preview.
  package static let previewLimit = 200

  /// `text` without what a reader of the message could not have seen.
  package static func clean(_ text: String) -> String {
    let source = Array(text.unicodeScalars)
    var kept = String.UnicodeScalarView()
    var previous: Unicode.Scalar?
    var index = 0
    while index < source.count {
      let scalar = source[index]
      index += 1
      if drawsNothing(scalar) {
        // `previous` is the last scalar KEPT, so the second of a run finds the first before it
        // and goes.
        let next = index < source.count ? source[index] : nil
        guard changesWhatIsDrawn(scalar, after: previous, before: next) else { continue }
      }
      kept.append(scalar)
      previous = scalar
      if scalar == blackFlag, let tags = drawnFlagTags(in: source[index...]) {
        kept.append(contentsOf: tags)
        index += tags.count
      }
    }
    return String(kept)
  }

  /// `text` cleaned and cut to `limit` characters, and whether anything was cut.
  package static func bounded(_ text: String, limit: Int) -> (text: String, truncated: Bool) {
    let cleaned = clean(text)
    guard cleaned.count > limit else { return (cleaned, false) }
    return (String(cleaned.prefix(limit)) + "…", true)
  }

  /// Whether a reader sees nothing where `scalar` is.
  private static func drawsNothing(_ scalar: Unicode.Scalar) -> Bool {
    let properties = scalar.properties
    if properties.isDefaultIgnorableCodePoint { return true }
    // The marks around an interlinear note, which are invisible without having the property.
    if (0xFFF9...0xFFFB).contains(scalar.value) { return true }
    return properties.generalCategory == .control && !properties.isWhitespace
  }

  /// Whether an invisible scalar does something to its neighbors that a reader sees.
  private static func changesWhatIsDrawn(
    _ scalar: Unicode.Scalar, after previous: Unicode.Scalar?, before next: Unicode.Scalar?
  ) -> Bool {
    guard let previous else { return false }
    switch scalar.value {
    case 0xFE0E, 0xFE0F:
      // A digit, `#` and `*` count as emoji only as the start of a keycap.
      return isEmoji(previous)
        || (previous.properties.isEmoji && next?.value == 0x20E3)
    case 0x200D:
      if isEmoji(previous) || previous.value == 0xFE0F { return next.map(isEmoji) ?? false }
      return shapesWithJoiners(previous)
    case 0x200C:
      return shapesWithJoiners(previous)
    default:
      return false
    }
  }

  private static func isEmoji(_ scalar: Unicode.Scalar) -> Bool {
    scalar.properties.isEmoji && !scalar.isASCII
  }

  /// Whether `scalar` is a letter or mark of a script in which a joiner changes a letter's form.
  /// Anywhere else (Latin, Cyrillic, Chinese) it draws nothing, so one after each letter would
  /// be hidden text.
  private static func shapesWithJoiners(_ scalar: Unicode.Scalar) -> Bool {
    guard joiningScripts.contains(where: { $0.contains(scalar.value) }) else { return false }
    switch scalar.properties.generalCategory {
    case .nonspacingMark, .spacingMark, .enclosingMark: return true
    default: return scalar.properties.isAlphabetic
    }
  }

  private static let joiningScripts: [ClosedRange<UInt32>] = [
    0x0600...0x08FF,  // Arabic, Syriac, N'Ko and Mandaic
    0x0900...0x0DFF,  // the scripts of India and Sri Lanka
    0x0F00...0x109F,  // Tibetan and Burmese
    0x1780...0x18AF,  // Khmer and Mongolian
    0x1900...0x1CFF,  // Limbu to the Vedic marks, Balinese among them
    0xA800...0xABFF,  // Syloti Nagri to Meetei Mayek
    0xFB50...0xFDFF, 0xFE70...0xFEFC,  // Arabic presentation forms
    0x10A00...0x10FFF,  // Kharoshthi to the later joining scripts of Iran and Central Asia
    0x11000...0x11FFF,  // Brahmi and the scripts written from it
    0x1E900...0x1E95F,  // Adlam
  ]

  private static let blackFlag: Unicode.Scalar = "\u{1F3F4}"

  /// The flags drawn from a black flag and tags, as the tag characters after it.
  private static let drawnFlags: [[Unicode.Scalar]] = ["gbeng", "gbsct", "gbwls"].map { region in
    region.unicodeScalars.compactMap { Unicode.Scalar(0xE0000 + $0.value) } + ["\u{E007F}"]
  }

  private static func drawnFlagTags(in rest: ArraySlice<Unicode.Scalar>) -> [Unicode.Scalar]? {
    drawnFlags.first { rest.starts(with: $0) }
  }
}
