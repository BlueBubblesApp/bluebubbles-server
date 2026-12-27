//  RowHover
//  The highlight under the pointer on a row that goes somewhere.
//
//  A row in a card that opens another page looks like the rows around it that do not; a
//  chevron alone is easy to miss. The highlight says "this one takes a press" before the
//  press, the way a sidebar row does.
//
//  Unanimated. A row that fades under the pointer reads as slower than the pointer, which
//  is the opposite of the reassurance a hover highlight exists to give.

import SwiftUI

private struct RowHoverModifier: ViewModifier {
  let bleed: CGFloat
  @State private var isHovering = false

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(
      cornerRadius: SettingsMetrics.rowCornerRadius, style: .continuous)
    content
      .padding(.horizontal, bleed)
      // The shape the highlight is drawn in is the shape that takes the click.
      .contentShape(shape)
      .background {
        if isHovering { shape.fill(Color.primary.opacity(RowHoverModifier.fillOpacity)) }
      }
      .padding(.horizontal, -bleed)
      .onHover { isHovering = $0 }
  }

  /// Faint enough to sit under text in either appearance without costing it contrast.
  private static let fillOpacity = 0.06
}

extension View {
  /// Highlights the row while the pointer is over it.
  ///
  /// - Parameter bleed: how far the highlight reaches past the row's own edges, so the
  ///   row's text keeps its alignment with the rows around it and does not touch the
  ///   highlight's edge.
  func rowHover(bleed: CGFloat = 8) -> some View {
    modifier(RowHoverModifier(bleed: bleed))
  }
}
