//  SettingsRowWidths
//  How one settings row divides its width between the words and the control beside them.
//
//  The control gets what it uses, up to a cap, and the words get the rest. A caller naming its
//  control's width instead is a rule each new row can forget, and forgetting it squeezes the
//  explanation beside a checkbox into half the row. Off the view so the arithmetic can be
//  asserted; `SettingsRow` measures and places.

import CoreGraphics

package enum SettingsRowWidths {
  /// The least space between the words and the control.
  package static let spacing: CGFloat = 24

  /// The most a control may take of a row `row` wide whose words would run `words` wide on
  /// one line. Never past `cap`. A narrow row is shared evenly, unless the words are short
  /// enough to leave the control more.
  package static func controlLimit(row: CGFloat, words: CGFloat, cap: CGFloat) -> CGFloat {
    let room = max(0, row - spacing)
    return min(cap, max(room / 2, room - words))
  }

  /// What is left for the words beside a control `control` wide.
  package static func words(row: CGFloat, control: CGFloat) -> CGFloat {
    max(0, row - (control > 0 ? control + spacing : 0))
  }
}
