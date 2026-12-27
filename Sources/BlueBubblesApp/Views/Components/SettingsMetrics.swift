//  SettingsMetrics
//  The app's measurements, stated once: widths, padding, spacing, corner radii, sheet sizes.
//
//  A measurement typed at a call site belongs to whichever view was edited most recently, and
//  the copies drift. Twenty-four corner radii were typed out in eight values, with an
//  onboarding choice at 14 beside the cards at 16 and a migration step at 10, and the
//  sheets declared their sizes through two parameters, a raw `frame` and a hard-coded
//  minimum. Each token here names WHAT the measurement is for, so a change to "how round is a
//  card" is one line, and a view reading a token cannot disagree with its neighbor.
//
//  What is NOT here is a one-off: a chart's height, a glyph's point size, the width a single
//  picker happens to need. Those stay at their call site, because naming them would claim a
//  sameness nothing else shares. A one-off corner radius stays in the file of the one control
//  that has it, as a named constant saying what it is relative to.
//
//  `DesignTokenPolicyTests` refuses a literal `cornerRadius:` number and a literal ideal
//  sheet size anywhere under `Views/` but here.

import SwiftUI

enum SettingsMetrics {
  /// Every page's column stops widening here, and it is ONE width for every page.
  ///
  /// The column is centered, so its width decides where every page's leading edge is. Two
  /// widths put the cards at two different x positions, and the content steps sideways each
  /// time the sidebar selection moves between a settings page and a table or the dashboard.
  ///
  /// The value is a compromise between the two things a page holds. A settings row's label
  /// and control drift apart as the column widens, and stop reading as one thing; a table's
  /// four columns (Name, Phone, Email, Account) wrap the addresses they exist to show when
  /// it narrows, and Home's chart beside a list becomes a chart above one. On a 2000-point
  /// window it is still a centered column rather than a full-bleed sheet.
  static let maximumPageWidth: CGFloat = 960
  static let pagePadding: CGFloat = 28
  static let sectionSpacing: CGFloat = 26
  static let cardPadding: CGFloat = 22
  static let rowSpacing: CGFloat = 20
  /// The widest a row's control gets, so a column of fields lines up. One that uses less
  /// takes less, and its explanation gets the rest (`SettingsRowWidths`).
  static let controlWidth: CGFloat = 320

  // MARK: - Inside a card

  /// The gap between the blocks a card stacks: its title, a paragraph, a row of controls, a
  /// list. `TitledCard` uses it, and so does every card that stacks its own; the titled
  /// cards had used 6, 8 and 10 with nothing to choose between them.
  static let cardStackSpacing: CGFloat = 12
  /// The width of the symbol leading a row in a list, so the text after it starts at one x
  /// whatever the symbol: `person.3.fill` is wider than `person.fill`, and a list without a
  /// fixed column starts its names at two different places.
  static let iconColumnWidth: CGFloat = 22

  // MARK: - Corner radii

  /// A card: `ContentCard`, a settings section. A card on Home and a card on a
  /// settings page are visibly the same object because they share this.
  static let cardCornerRadius: CGFloat = 16
  /// A surface smaller than a card that stands on its own rather than inside one's content:
  /// a drop zone, an onboarding choice, a migration step.
  static let tileCornerRadius: CGFloat = 12
  /// A field, or a block, inside a card: a text box, a search box, a box of results, a block
  /// of monospaced text, a table clipped to the card around it, a chart's placeholder.
  static let fieldCornerRadius: CGFloat = 8
  /// The highlight behind one row of a list: hover, selection, the current step. The same
  /// value as a field, and a separate token because it is a different thing that could
  /// change on its own; a highlight inset inside a field subtracts the inset from this
  /// (`ConversationRow`), so its corners stay concentric with the box around it.
  static let rowCornerRadius: CGFloat = 8
}

/// The size a sheet opens at, and the smallest it can be dragged to.
///
/// A sheet declares a minimum and an IDEAL, never a fixed size, so a person can make one
/// larger under a bigger text size; the minimum is what keeps the footer reachable. Named by
/// what the sheet holds rather than by its numbers, because numbers written per sheet drift:
/// widths and heights that differ for no reason any file gives.
///
/// The main window's minimum height is set by the tallest of these (`onboarding`), because a
/// sheet taller than its window draws its footer off the bottom, out of reach.
struct SheetSize: Equatable {
  let ideal: CGSize
  let minimum: CGSize

  /// What a `SheetScaffold` may shrink to.
  static let scaffoldMinimum = CGSize(width: 520, height: 440)

  /// A form of several sections: composing a scheduled message, editing a webhook.
  static let form = SheetSize(ideal: CGSize(width: 640, height: 660))
  /// One service's settings, or one record to read: `ConfigureSheet`, the audit inspector.
  static let detail = SheetSize(ideal: CGSize(width: 640, height: 560))
  /// A few rows and nothing that scrolls far: the HTTP listener.
  static let short = SheetSize(ideal: CGSize(width: 640, height: 460))
  /// A single question with a short answer: the Firebase setup prompts.
  static let prompt = SheetSize(ideal: CGSize(width: 560, height: 460))
  /// The migration wizard, a list of steps with its own chrome.
  static let migration = SheetSize(
    ideal: CGSize(width: 720, height: 560), minimum: CGSize(width: 600, height: 460))
  /// Onboarding, a rail beside the step: the tallest sheet in the app.
  static let onboarding = SheetSize(
    ideal: CGSize(width: 900, height: 640), minimum: CGSize(width: 820, height: 560))

  init(ideal: CGSize, minimum: CGSize = SheetSize.scaffoldMinimum) {
    self.ideal = ideal
    self.minimum = minimum
  }
}

extension View {
  /// Frames a sheet's root view at `size`: its minimum and its ideal, never a fixed size.
  func sheetFrame(_ size: SheetSize) -> some View {
    frame(
      minWidth: size.minimum.width, idealWidth: size.ideal.width,
      minHeight: size.minimum.height, idealHeight: size.ideal.height)
  }
}
