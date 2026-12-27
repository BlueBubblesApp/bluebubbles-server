//  IconHue
//  The color of an icon tile, and which kind of service gets which.
//
//  A tile's color says what KIND of thing a row is, so a list of services can be scanned by
//  kind before a word is read. It never says how the thing is doing: that is a `StatusTone`,
//  and the hues here leave out every color a tone uses (green, orange, red, yellow), so a
//  page of tiles cannot be mistaken for a page of warnings and the one colored status
//  symbol on it still stands out.
//
//  Off the view so the mapping can be asserted: every category has a hue, and no two
//  categories that sit next to each other on the Integrations page share one.

import BBServiceKit

package enum IconHue: Hashable, CaseIterable, Sendable {
  case blue, cyan, indigo, purple, pink, teal, brown, graphite

  /// The hue for a service of this category.
  package init(_ category: ServiceCategory) {
    switch category {
    case .reverseProxy: self = .blue
    case .eventSink: self = .purple
    case .messaging: self = .indigo
    case .messageSource: self = .teal
    case .contacts: self = .pink
    case .networking: self = .cyan
    case .system: self = .graphite
    case .integration: self = .brown
    }
  }
}
