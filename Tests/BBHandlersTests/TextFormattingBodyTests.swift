//  TextFormattingBodyTests
//  `textFormatting` in a request body, as a client would send it.

import BBCore
import BBHTTPAPI
import BBHandlers
import BBInterfaces
import BBPrivateAPIContract
import BBSerialization
import Foundation
import Testing

@Suite("textFormatting request bodies")
struct TextFormattingBodyTests {

  @Test("The reference's shape parses, with the added effect")
  func parses() throws {
    let body = try JSONValue.parse(
      Data(
        #"[{"start":0,"length":5,"styles":["bold","italic"]},{"start":6,"length":3,"styles":[],"effect":"shake"}]"#
          .utf8))
    let ranges = try TextFormattingBody.parse(body)
    #expect(
      ranges == [
        FormattedRange(start: 0, length: 5, styles: [.bold, .italic]),
        FormattedRange(start: 6, length: 3, styles: [], effect: .shake),
      ])
  }

  @Test("Absent means no formatting; a non-array is refused")
  func absentAndWrongType() throws {
    #expect(try TextFormattingBody.parse(nil).isEmpty)
    #expect(throws: InterfaceError.self) { try TextFormattingBody.parse(.string("bold")) }
  }

  /// The reference's `hasTextFormatting` is
  /// `Array.isArray(formatting) && formatting.length > 0`: null is no formatting there, and
  /// was a 400 here.
  @Test("Null means no formatting, as it does in the reference")
  func nullIsNone() throws {
    #expect(try TextFormattingBody.parse(.null).isEmpty)
    let body = try JSONValue.parse(Data(#"{"textFormatting":null}"#.utf8))
    #expect(try TextFormattingBody.parse(body["textFormatting"]).isEmpty)
  }

  /// `Number.isInteger(2.0)` is true in the reference's bounds check, and a parsed `2.0` is a
  /// `.double` here. A numeric string is not an integer to either.
  @Test("A whole-number double is an integer bound; a numeric string is not")
  func integralDoubleBounds() throws {
    let body = try JSONValue.parse(
      Data(#"[{"start":2.0,"length":3.0,"styles":["bold"]}]"#.utf8))
    #expect(
      try TextFormattingBody.parse(body) == [FormattedRange(start: 2, length: 3, styles: [.bold])])

    let fraction = try JSONValue.parse(Data(#"[{"start":0.5,"length":1,"styles":[]}]"#.utf8))
    #expect(throws: InterfaceError.self) { try TextFormattingBody.parse(fraction) }
    let quoted = try JSONValue.parse(Data(#"[{"start":"0","length":1,"styles":[]}]"#.utf8))
    #expect(throws: InterfaceError.self) { try TextFormattingBody.parse(quoted) }
  }

  @Test("An unknown style is refused with the reference's sentence")
  func unknownStyle() throws {
    let body = try JSONValue.parse(Data(#"[{"start":0,"length":1,"styles":["blink"]}]"#.utf8))
    #expect(throws: InterfaceError.self) { try TextFormattingBody.parse(body) }
    do {
      _ = try TextFormattingBody.parse(body)
    } catch let error as InterfaceError {
      #expect(error.errorMessage == "textFormatting[0].styles contains unsupported value: blink")
    }
  }

  @Test("An unknown effect is refused and the known ones are listed")
  func unknownEffect() throws {
    let body = try JSONValue.parse(Data(#"[{"start":0,"length":1,"effect":"wobble"}]"#.utf8))
    do {
      _ = try TextFormattingBody.parse(body)
      Issue.record("expected a refusal")
    } catch let error as InterfaceError {
      #expect(error.errorMessage.contains("big, small, shake, nod, explode, ripple, bloom, jitter"))
    }
  }
}
