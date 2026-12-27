//  SettingsRowWidthsTests
//  How a settings row divides its width between its words and its control.

import BlueBubblesAppCore
import CoreGraphics
import Testing

@Suite("Settings row widths")
struct SettingsRowWidthsTests {

  @Test("The words beside a checkbox get all the width it does not use")
  func checkbox() {
    #expect(SettingsRowWidths.words(row: 420, control: 16) == 380)
    #expect(SettingsRowWidths.words(row: 420, control: 0) == 420)
  }

  @Test("A field is capped in a wide row, and in a narrow one leaves the words half")
  func field() {
    #expect(SettingsRowWidths.controlLimit(row: 900, words: 2_000, cap: 320) == 320)
    #expect(SettingsRowWidths.controlLimit(row: 424, words: 2_000, cap: 320) == 200)
  }

  @Test("Short words leave a field more than half of a narrow row")
  func shortWords() {
    #expect(SettingsRowWidths.controlLimit(row: 424, words: 100, cap: 320) == 300)
  }

  @Test("A row with no width divides to nothing, not to a negative width")
  func noWidth() {
    #expect(SettingsRowWidths.controlLimit(row: 0, words: 100, cap: 320) == 0)
    #expect(SettingsRowWidths.words(row: 10, control: 200) == 0)
  }
}
