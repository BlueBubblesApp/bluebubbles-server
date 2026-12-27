//  Motion
//  The app's animations, named once, and the two rules they share: none under Reduce
//  Motion, and none that the system has to draw frame by frame.
//
//  Three kinds, and each says something. A page ARRIVES, so a change of place reads as one
//  rather than as a redraw. A figure ROLLS to its next value, so a number that changed is
//  seen to change. A state's symbol CHANGES by one shrinking out as the next grows in
//  (`ChangingSymbol`), so "stopped" becoming "running" is an event and not a different
//  picture. Nothing under the pointer animates: a highlight that fades in reads as slower
//  than the pointer (`RowHover`).
//
//  What is NOT here, and why. An animation built from layers the window server moves
//  (opacity, scale, position, a transition between two views, rolling digits, a symbol's
//  bounce) costs nothing. One that SwiftUI has to rasterize itself on every frame holds
//  a large block of graphics memory for a second each time it runs, whatever its size:
//  true of a symbol morphing into another, a crossfade between two drawings of one
//  view, a canvas view, a drawing group, and a Swift Charts chart. So a symbol is never
//  morphed and a view's drawing is never crossfaded; the two symbols are two views.
//
//  Each is a modifier or a view here rather than a `withAnimation` at a call site, so
//  Reduce Motion is read in one place and a view cannot forget it.

import SwiftUI

enum Motion {
  /// A page or a settings tab arriving.
  static let arrival = Animation.easeOut(duration: 0.22)
  /// How far below its place an arriving page starts.
  static let arrivalRise: CGFloat = 8
  /// A figure or a symbol changing to its next value.
  static let change = Animation.snappy(duration: 0.35)
}

/// Fades the view in and lets it rise into place when it appears.
///
/// The view before it is gone at once and only the new one moves, so two pages are never on
/// screen together: a crossfade keeps the leaving page's toolbar items beside the arriving
/// page's for its duration.
private struct ArrivalModifier: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hasArrived = false

  func body(content: Content) -> some View {
    let isSettled = hasArrived || reduceMotion
    content
      .opacity(isSettled ? 1 : 0)
      .offset(y: isSettled ? 0 : Motion.arrivalRise)
      .onAppear {
        withAnimation(reduceMotion ? nil : Motion.arrival) { hasArrived = true }
      }
  }
}

/// Animates the view when `value` changes, and not at all under Reduce Motion.
struct ChangeModifier<Value: Equatable>: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let value: Value

  func body(content: Content) -> some View {
    content.animation(reduceMotion ? nil : Motion.change, value: value)
  }
}

extension View {
  /// The view arrives each time `id` changes: a page for the sidebar's selection, a
  /// settings tab for the tab. The id is the view's identity, so its scroll position and
  /// its own state start over with it, which is what arriving somewhere means.
  func arrives<ID: Hashable>(as id: ID) -> some View {
    modifier(ArrivalModifier()).id(id)
  }

  /// A figure whose digits roll to the next value rather than being swapped for it.
  /// Each digit is a layer of its own, so this is one of the free ones.
  func rollsFigure<Value: Equatable>(_ value: Value) -> some View {
    contentTransition(.numericText()).modifier(ChangeModifier(value: value))
  }
}
