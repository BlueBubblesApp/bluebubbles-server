//  IconTile
//  A symbol on a colored, rounded square: the glyph of a row that names a kind of thing.
//
//  A bare glyph in the text color makes every row of a list the same gray shape, and the
//  list is read a line at a time. A tile gives each row a mark that can be found by color
//  and shape first. What the color means is `IconHue`'s; with no hue the tile is the
//  neutral fill, which is how a row says the thing is switched off without a second symbol.

import BlueBubblesAppCore
import SwiftUI

struct IconTile: View {

  let symbol: String
  /// Nil draws the neutral tile: the thing is there, and off.
  var hue: IconHue?
  var size: CGFloat = IconTile.rowSize

  /// Beside a row's two lines of text.
  static let rowSize: CGFloat = 30
  /// Beside a page's large title.
  static let titleSize: CGFloat = 46

  var body: some View {
    RoundedRectangle(cornerRadius: size * Self.cornerRatio, style: .continuous)
      .fill(hue.map { AnyShapeStyle($0.color.gradient) } ?? AnyShapeStyle(.fill.tertiary))
      .frame(width: size, height: size)
      .overlay {
        Image(systemName: symbol)
          .font(.system(size: size * Self.glyphRatio, weight: .medium))
          .foregroundStyle(hue == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.white))
      }
      // The name beside it says what the glyph says.
      .accessibilityHidden(true)
  }

  /// The corner radius as a share of the side, so a tile is the same shape at every size.
  private static let cornerRatio: CGFloat = 0.27
  /// The glyph's point size as a share of the side.
  private static let glyphRatio: CGFloat = 0.5
}

extension IconHue {
  /// The system color for the hue, which follows the appearance and Increase Contrast.
  var color: Color {
    switch self {
    case .blue: .blue
    case .cyan: .cyan
    case .indigo: .indigo
    case .purple: .purple
    case .pink: .pink
    case .teal: .teal
    case .brown: .brown
    case .graphite: .gray
    }
  }
}
