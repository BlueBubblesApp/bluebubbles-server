//  MasonryArrangement
//  Where each card goes when cards of different heights share columns.
//
//  A grid of rows makes every card in a row the height of the tallest, and a dashboard
//  whose cards hold two figures or a chart is then mostly the short cards' empty space.
//  Columns instead: each card keeps its own height and goes under the shortest column so
//  far, so nothing is padded and the columns end near each other.
//
//  Off the layout that uses it (`MasonryColumns`), so the rule can be asserted without
//  SwiftUI.

import Foundation

package enum MasonryArrangement {

  /// How many columns fit. Never more than there are items, so two cards on a wide window
  /// share the width rather than leaving an empty third column.
  package static func columns(
    for width: CGFloat, minimumColumnWidth: CGFloat, spacing: CGFloat, itemCount: Int
  ) -> Int {
    let fitting = Int((width + spacing) / (minimumColumnWidth + spacing))
    return max(1, min(fitting, max(1, itemCount)))
  }

  /// The width each column gets.
  package static func columnWidth(for width: CGFloat, columns: Int, spacing: CGFloat) -> CGFloat {
    max(0, (width - CGFloat(columns - 1) * spacing) / CGFloat(columns))
  }

  /// One frame per item, in the order given, relative to the layout's origin.
  ///
  /// Each item goes in the shortest column, and in the leftmost of equals, so the first row
  /// reads left to right in the order the page wrote the cards and the result does not
  /// depend on anything but the heights.
  package static func frames(
    heights: [CGFloat], columns: Int, columnWidth: CGFloat, spacing: CGFloat
  ) -> [CGRect] {
    var bottoms = [CGFloat](repeating: 0, count: max(1, columns))
    return heights.map { height in
      var column = 0
      for candidate in bottoms.indices where bottoms[candidate] < bottoms[column] {
        column = candidate
      }
      let top = bottoms[column] == 0 ? 0 : bottoms[column] + spacing
      bottoms[column] = top + height
      return CGRect(
        x: CGFloat(column) * (columnWidth + spacing), y: top, width: columnWidth, height: height)
    }
  }
}
