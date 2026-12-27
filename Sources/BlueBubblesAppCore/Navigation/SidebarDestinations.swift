//  SidebarDestinations
//  Which pages the sidebar offers, under which headings, and where the selection goes when
//  one of them leaves.
//
//  Every page but one is always there. The Audit Log is the exception: it is a view of a
//  feature that ships switched off, and a row for an empty table that says "turn the feature
//  on" is a row most installs would see for ever. So the row appears when the audit log is
//  on and goes when it is off, and this type is the rule for both, off the view so a test can
//  assert it without touching SwiftUI.
//
//  Two decisions worth stating. Unknown is HIDDEN: before the server has started nothing has
//  read the switch, and a row that appears on launch and vanishes when the server reads its
//  settings is worse than one that appears once the answer is known. And a selected page that
//  leaves falls back to Home rather than to the nearest row, because "nearest" depends on an
//  order the person did not choose.
//
//  See `Sources/BlueBubblesApp/AGENTS.md`.

import BBBuiltIns
import BBServiceKit
import Foundation

package enum SidebarDestinations {

  /// The rows, in sidebar order.
  ///
  /// - Parameter auditLogEnabled: Whether the audit log is switched on, or nil when nothing
  ///   has read the switch yet (the server is not running).
  package static func visible(auditLogEnabled: Bool?) -> [Destination] {
    Destination.allCases.filter { destination in
      switch destination {
      case .auditLog: auditLogEnabled == true
      default: true
      }
    }
  }

  /// The rows under their headings. A group with no visible row is left out, so a heading
  /// never stands over nothing, and the rows keep the order `visible` gave them, which is
  /// the order the shortcuts count in.
  package static func sections(visible: [Destination]) -> [SidebarSection] {
    SidebarGroup.allCases.compactMap { group in
      let rows = visible.filter { $0.group == group }
      return rows.isEmpty ? nil : SidebarSection(group: group, destinations: rows)
    }
  }

  /// A section's rows, in order: each page, and under Settings its tabs while Settings is
  /// the page in front.
  ///
  /// The tabs are there only then. Always shown they are eight rows nobody on Home needs,
  /// and the sidebar scrolls on every page; shown on arrival they are the page's own
  /// navigation, in the one place navigation is. They follow the SELECTION, not a
  /// disclosure a person could fold: folded, the detail column would show a tab the sidebar
  /// does not.
  package static func items(in section: SidebarSection, selection: Destination) -> [SidebarItem] {
    section.destinations.flatMap { destination -> [SidebarItem] in
      guard destination == .settings, selection == .settings else { return [.page(destination)] }
      return [.page(destination)] + SettingsTab.allCases.map(SidebarItem.settingsTab)
    }
  }

  /// Where the selection goes once the rows have changed: unchanged while its row is still
  /// there, Home otherwise.
  package static func resolvedSelection(_ current: Destination, visible: [Destination])
    -> Destination
  {
    visible.contains(current) ? current : .home
  }

  /// The sidebar page that IS a service's own page, or nil for one reached through
  /// Integrations. A link to such a service opens its row, so one page is not shown under two
  /// different highlights depending on what was pressed.
  package static func page(
    for service: ServiceIdentifier, connectionMethod: ServiceIdentifier?
  ) -> Destination? {
    if service == BuiltInManifests.ID.mcp { return .agents }
    return service == connectionMethod ? .connection : nil
  }

  /// The Go menu's pages, in order, with the digit ⌘ opens each with. The digits run out
  /// after nine, and the pages past them are still in the menu. Settings is excluded BY NAME:
  /// it has ⌘, already, and an item of its own in the app menu.
  package static func menuPages(visible: [Destination]) -> [(page: Destination, digit: Int?)] {
    visible.filter { $0 != .settings }.enumerated().map { index, page in
      (page, index < 9 ? index + 1 : nil)
    }
  }
}

/// One heading's run of sidebar rows.
package struct SidebarSection: Identifiable, Equatable {
  package let group: SidebarGroup
  package let destinations: [Destination]

  package var id: SidebarGroup { group }
}

/// A row the sidebar can select: a page, or one of Settings' tabs under it.
package enum SidebarItem: Hashable {
  case page(Destination)
  case settingsTab(SettingsTab)

  /// The row that is highlighted. In Settings it is the TAB, never the Settings row above
  /// it: one row is selected at a time, and the tab is the more exact answer to "where am
  /// I".
  package static func selected(page: Destination, settingsTab: SettingsTab) -> SidebarItem {
    page == .settings ? .settingsTab(settingsTab) : .page(page)
  }

  /// Where pressing the row goes. The Settings row opens Settings on the tab it was left
  /// on, which is what `Route.page` means for any page.
  package var route: Route {
    switch self {
    case .page(let destination): .page(destination)
    case .settingsTab(let tab): .settings(tab)
    }
  }
}
