//  PhraseFormatting
//  Formatting named by the words it applies to, rather than by where they are.
//
//  `FormattedRange` counts UTF-16 units, which a client's string type gives it for nothing
//  and a language model cannot count. So a caller names the words, and the positions are
//  worked out here. Words that appear more than once are styled every time: a caller that
//  wants one of them names more of the sentence around it.

import BBPrivateAPIContract
import Foundation

package struct PhraseFormatting: Sendable, Equatable {
  package let phrase: String
  package let styles: [String]
  package let effect: String?

  package static let styleNames = TextStyle.allCases.map(\.rawValue)
  package static let effectNames = TextEffect.allCases.map(\.rawValue)

  package init(phrase: String, styles: [String] = [], effect: String? = nil) {
    self.phrase = phrase
    self.styles = styles
    self.effect = effect
  }

  /// Where each entry applies in `text`.
  ///
  /// - Throws: `InterfaceError.invalidRequest` for a name that is not a style or an effect,
  ///   an entry that asks for neither, and words that are not in `text`.
  package static func ranges(
    for entries: [PhraseFormatting], in text: String
  ) throws -> [FormattedRange] {
    let whole = text as NSString
    return try entries.flatMap { entry in
      let styles = try entry.styles.map { name in
        guard let style = TextStyle(rawValue: name) else {
          throw InterfaceError.invalidRequest(
            "a style must be one of " + styleNames.joined(separator: ", "))
        }
        return style
      }
      let effect = try entry.effect.map { name in
        guard let effect = TextEffect(rawValue: name) else {
          throw InterfaceError.invalidRequest(
            "an effect must be one of " + effectNames.joined(separator: ", "))
        }
        return effect
      }
      guard !styles.isEmpty || effect != nil else {
        throw InterfaceError.invalidRequest("formatting must name a style or an effect")
      }
      let found = occurrences(of: entry.phrase, in: whole)
      guard !found.isEmpty else {
        throw InterfaceError.invalidRequest(
          "the words to format must appear in the message exactly as given")
      }
      return found.map {
        FormattedRange(start: $0.location, length: $0.length, styles: styles, effect: effect)
      }
    }
  }

  private static func occurrences(of phrase: String, in text: NSString) -> [NSRange] {
    guard !phrase.isEmpty else { return [] }
    var found: [NSRange] = []
    var start = 0
    while start < text.length {
      let match = text.range(
        of: phrase, options: .literal,
        range: NSRange(location: start, length: text.length - start))
      guard match.location != NSNotFound, match.length > 0 else { break }
      found.append(match)
      start = match.location + match.length
    }
    return found
  }
}
