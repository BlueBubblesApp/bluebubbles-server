//  MasonryArrangementTests
//  Cards of different heights share columns without padding, in an order that does not jump.

import BlueBubblesAppCore
import Foundation
import Testing

@Suite("Masonry arrangement")
struct MasonryArrangementTests {

  @Test("As many columns as fit, never more than there are cards, and never none")
  func columnCount() {
    let columns = { (width: CGFloat, count: Int) in
      MasonryArrangement.columns(
        for: width, minimumColumnWidth: 380, spacing: 16, itemCount: count)
    }
    #expect(columns(776, 5) == 2)  // 380 + 16 + 380 exactly
    #expect(columns(775, 5) == 1)
    #expect(columns(1200, 5) == 3)
    // Two cards on a wide window share it rather than leaving an empty third column.
    #expect(columns(1200, 2) == 2)
    #expect(columns(100, 5) == 1)
    #expect(columns(1200, 0) == 1)
  }

  @Test("The columns and the gaps between them fill the width")
  func columnWidth() {
    #expect(MasonryArrangement.columnWidth(for: 776, columns: 2, spacing: 16) == 380)
    #expect(MasonryArrangement.columnWidth(for: 500, columns: 1, spacing: 16) == 500)
    #expect(MasonryArrangement.columnWidth(for: 0, columns: 3, spacing: 16) == 0)
  }

  @Test("Each card keeps its height and goes under the shortest column")
  func shortestColumn() {
    let frames = MasonryArrangement.frames(
      heights: [100, 300, 50, 50], columns: 2, columnWidth: 200, spacing: 10)
    // The first row fills left to right.
    #expect(frames[0] == CGRect(x: 0, y: 0, width: 200, height: 100))
    #expect(frames[1] == CGRect(x: 210, y: 0, width: 200, height: 300))
    // The left column is the shorter one twice running, so both go there, a gap apart.
    #expect(frames[2] == CGRect(x: 0, y: 110, width: 200, height: 50))
    #expect(frames[3] == CGRect(x: 0, y: 170, width: 200, height: 50))
  }

  @Test("Between columns of equal height the leftmost takes the card")
  func leftmostOfEquals() {
    let frames = MasonryArrangement.frames(
      heights: [100, 100, 40], columns: 2, columnWidth: 200, spacing: 10)
    #expect(frames[2].minX == 0)
    #expect(frames[2].minY == 110)
  }

  @Test("One column is a plain stack, and no cards is no frames")
  func degenerateCases() {
    let stacked = MasonryArrangement.frames(
      heights: [10, 20, 30], columns: 1, columnWidth: 300, spacing: 5)
    #expect(stacked.map(\.minY) == [0, 15, 40])
    #expect(stacked.allSatisfy { $0.minX == 0 && $0.width == 300 })
    #expect(
      MasonryArrangement.frames(heights: [], columns: 3, columnWidth: 100, spacing: 5).isEmpty)
  }
}
