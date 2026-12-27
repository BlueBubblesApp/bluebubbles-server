//  BuiltOnce
//  An object a view owns, built the first time the view reads it and never again.
//
//  `@State` keeps the FIRST value it was given for a view's identity, but it is handed a new
//  one on every re-initialization of the view, and SwiftUI re-initializes a view each time
//  its parent's body runs. `State(initialValue: Model(…))` therefore builds a model on every
//  pass and throws all but the first away: a `FieldEditor` (and its `OwnedTask`) per
//  settings row per redraw, an `OnboardingSession` with nine closures per sheet redraw. The
//  argument here is an autoclosure, so a pass that finds the object already built evaluates
//  nothing but a small box.
//
//  The projected value is a `Bindable`, so `$page.search` binds as it did on `@State`.
//  `ViewPlumbingPolicyTests` refuses `State(initialValue:)` and `State(wrappedValue:)` under
//  `Views/`, which is the shape this replaces.

import Observation
import SwiftUI

@MainActor
@propertyWrapper
struct BuiltOnce<Object: AnyObject & Observable>: DynamicProperty {

  /// Holds the recipe until the first read, then the object. Not observable: it changes
  /// once, during the first body that reads it, and what a view follows is the object.
  @MainActor
  private final class Box {
    private enum Content {
      case recipe(() -> Object)
      case built(Object)
    }

    private var content: Content

    init(_ make: @escaping () -> Object) { content = .recipe(make) }

    var object: Object {
      switch content {
      case .built(let object):
        return object
      case .recipe(let make):
        // The recipe is dropped as it runs, so whatever it captured is released with it.
        let object = make()
        content = .built(object)
        return object
      }
    }
  }

  @State private var box: Box

  init(wrappedValue make: @autoclosure @escaping () -> Object) {
    _box = State(initialValue: Box(make))
  }

  var wrappedValue: Object { box.object }

  var projectedValue: Bindable<Object> { Bindable(box.object) }
}
