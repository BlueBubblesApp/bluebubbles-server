//  MasonryColumns
//  Cards in columns, each as tall as its own content.
//
//  For a dashboard whose cards differ in height: two figures beside a chart. A row-based
//  grid pads the short card to the tall one's height; this stacks each card under the
//  shortest column instead, so no card carries empty space. Where they go is
//  `MasonryArrangement`'s; this measures and places.
//
//  Measured once per width. `sizeThatFits` and `placeSubviews` need the same frames for the
//  same width, and SwiftUI asks `sizeThatFits` more than once in a pass, so without the
//  cache every card, charts included, is measured several times per layout. SwiftUI resets
//  the cache through `updateCache` when the subviews change.
//
//  Not lazy, which is right for a handful of cards all on screen together.

import BlueBubblesAppCore
import SwiftUI

struct MasonryColumns: Layout {
  /// Columns are added while each can be at least this wide.
  var minimumColumnWidth: CGFloat
  var spacing: CGFloat = 16

  /// The last arrangement and the width it was for.
  struct Cache {
    var width: CGFloat?
    var frames: [CGRect] = []
  }

  func makeCache(subviews: Subviews) -> Cache { Cache() }

  func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = Cache() }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
    let width = proposal.width ?? minimumColumnWidth
    let frames = arrange(width: width, subviews: subviews, cache: &cache)
    return CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache
  ) {
    let frames = arrange(width: bounds.width, subviews: subviews, cache: &cache)
    for (subview, frame) in zip(subviews, frames) {
      subview.place(
        at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
        proposal: ProposedViewSize(frame.size))
    }
  }

  private func arrange(width: CGFloat, subviews: Subviews, cache: inout Cache) -> [CGRect] {
    if cache.width == width { return cache.frames }
    let columns = MasonryArrangement.columns(
      for: width, minimumColumnWidth: minimumColumnWidth, spacing: spacing,
      itemCount: subviews.count)
    let columnWidth = MasonryArrangement.columnWidth(
      for: width, columns: columns, spacing: spacing)
    let heights = subviews.map {
      $0.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil)).height
    }
    let frames = MasonryArrangement.frames(
      heights: heights, columns: columns, columnWidth: columnWidth, spacing: spacing)
    cache = Cache(width: width, frames: frames)
    return frames
  }
}
