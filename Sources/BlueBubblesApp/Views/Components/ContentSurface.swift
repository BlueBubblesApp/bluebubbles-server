//  ContentSurface
//  What content sits on: a quiet fill that samples nothing, on every macOS this app runs on.
//
//  Glass is for what floats over content, which here is the system's toolbar and sidebar
//  and a prominent button on them (`prominentGlassButton`). A card of settings rows or a
//  dashboard figure is content. Glass under it has nothing moving behind it to refract, so it draws as a flat gray box, and it
//  still samples what is behind the window: a card the size of a page tints itself with the
//  desktop, and a paragraph on it loses contrast against whatever that desktop is.
//
//  So content gets a system fill instead. It is laid over the window background rather than
//  sampled from behind it, it nests (a field inside a card is one step stronger again, with
//  no second rule), and macOS 14 draws the same thing macOS 26 does.

import SwiftUI

/// The fill, and the hairline a person who asked for more contrast gets around it.
private struct ContentSurfaceModifier: ViewModifier {
  /// The fill alone separates a card from the page by a few percent of lightness, which is
  /// the point and is also exactly what Increase Contrast exists to overrule.
  @Environment(\.colorSchemeContrast) private var contrast

  var cornerRadius: CGFloat
  var tint: Color?

  private var shape: RoundedRectangle {
    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
  }

  func body(content: Content) -> some View {
    content.background(
      shape
        .fill(.fill.quaternary)
        .overlay(shape.fill(tint ?? .clear))
        .overlay(
          shape.strokeBorder(
            Color(nsColor: .separatorColor), lineWidth: contrast == .increased ? 1 : 0))
    )
  }
}

extension View {
  /// The surface for content: a card, a tile, a field, a box of results.
  ///
  /// `tint` washes the surface with a color rather than replacing it. Keep it faint: it says
  /// "this one is different from its neighbors", it does not color a card in.
  func contentSurface(
    cornerRadius: CGFloat = SettingsMetrics.tileCornerRadius, tint: Color? = nil
  ) -> some View {
    modifier(ContentSurfaceModifier(cornerRadius: cornerRadius, tint: tint))
  }
}

/// A card: the padding and the corner radius every card in the app shares, on
/// `contentSurface`, so a card on Home and a card on a settings page are visibly the same
/// object.
struct ContentCard<Content: View>: View {
  /// A faint wash, for the rare card that has to read as different from the others in its
  /// stack. `nil`, which nearly every call site wants, is the plain surface.
  var tint: Color?
  private let content: Content

  init(tint: Color? = nil, @ViewBuilder content: () -> Content) {
    self.tint = tint
    self.content = content()
  }

  var body: some View {
    content
      .padding(SettingsMetrics.cardPadding)
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentSurface(cornerRadius: SettingsMetrics.cardCornerRadius, tint: tint)
  }
}
