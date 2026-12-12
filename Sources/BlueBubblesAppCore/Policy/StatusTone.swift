//  StatusTone
//  What a piece of status is about, which decides its color and its symbol.
//
//  One vocabulary for notices, footnotes, status dots, Home's tiles and every list that
//  colors a row by its state. Separate vocabularies drift: with one per surface, a starting
//  server was a warning in the sidebar and unknown on Home, and "unknown" was a question mark
//  in one place and a dashed circle in another. Here a judgment reads the same wherever it
//  is drawn, and a new place to draw one has nothing to invent. A view that colors by state
//  maps its state to a tone and takes `tint` (and `symbol`, where it draws one), never a
//  `Color` of its own. The color is the app's (`StatusTone+Tint.swift`), so the vocabulary
//  and every rule that answers with it build without SwiftUI.
//
//  Not a View, and not nested in one, so a rule that answers with a tone can be asserted;
//  touching a SwiftUI `View` type from a test process traps.
//
//  See `Sources/BlueBubblesApp/CLAUDE.md`.

import BBCore

package enum StatusTone: Equatable, Sendable {
  /// No judgment: how something works, or a state that is neither good nor bad (not known
  /// yet, switched off, on its way up). The default, and the one with no color: a
  /// description is not a problem, and a page full of colored symbols teaches people to
  /// ignore the colored one that matters.
  case informational
  /// Working, confirmed. Sparingly: most things that work say nothing at all.
  case good
  /// Not broken, but waiting on a person or short of something.
  case attention
  /// Broken, and it will stay broken until somebody acts.
  case problem

  /// The symbol for a tone drawn on its own (a status dot, a tile), where nothing else on
  /// the line says what kind of state it is. A notice or a footnote picks a symbol for what
  /// it SAYS and takes only the color from here.
  package var symbol: String {
    switch self {
    case .informational: "circle.dashed"
    case .good: "checkmark.circle.fill"
    case .attention: "exclamationmark.triangle.fill"
    case .problem: "xmark.circle.fill"
    }
  }
}

extension ServerPhase {

  /// How the server's state reads at a glance, for the sidebar and for Home.
  ///
  /// On its way up or down is `informational`, not `attention`: nothing is wrong and nothing
  /// is asked of anybody, and the sidebar turning amber for the length of every start
  /// trained people to read amber as routine. Waiting on a migration IS asked of somebody.
  package var tone: StatusTone {
    switch self {
    case .running: .good
    case .failed: .problem
    case .migrationRequired: .attention
    case .idle, .starting, .waiting, .stopping: .informational
    }
  }
}

extension StatusTone {

  /// An alert's severity as a tone. `info` says nothing about the state of anything, and
  /// `success` is the one alert that reports a thing working.
  package init(_ severity: Severity) {
    switch severity {
    case .critical, .error: self = .problem
    case .warning: self = .attention
    case .success: self = .good
    case .info: self = .informational
    }
  }
}
