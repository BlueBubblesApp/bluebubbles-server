//  ChangingSymbol
//  A symbol that says its state changed: the old one shrinks out as the new one grows in.
//
//  Two views and a transition between them, NOT one image whose symbol is morphed. A morph
//  (a symbol-replace content transition, in SwiftUI or AppKit) is rasterized frame by
//  frame and holds a large block of graphics memory for a second per run; two images
//  scaling and fading are layers, and measure nothing. See `Motion`.
//
//  Font and color come from the caller, as they would for an `Image`.

import SwiftUI

struct ChangingSymbol: View {

  let systemName: String

  var body: some View {
    // The stack is what stays put while one image leaves and the other arrives; the name
    // is the image's identity, which is what makes a new name a new view.
    ZStack {
      Image(systemName: systemName)
        .id(systemName)
        .transition(.scale(scale: Self.shrunk).combined(with: .opacity))
    }
    .modifier(ChangeModifier(value: systemName))
  }

  /// How small the leaving symbol gets, and the arriving one starts.
  private static let shrunk: CGFloat = 0.5
}
