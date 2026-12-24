//  Route
//  Where the window can be sent: a sidebar page, a settings tab, or a service's own page.
//
//  One value, and one door (`AppModel.navigate(to:)`), because a destination is usually two
//  slots at once: a settings tab is the tab AND the Settings page, a service's page is the
//  Integrations page AND the service pushed on top of it, unless it has a row of its own. Set by hand, every call site has to
//  remember both, and one that forgets lands on the right page with the wrong thing showing,
//  or on the wrong page with the right thing pushed out of sight. Only `AppModel` writes the
//  sidebar selection.

import BBServiceKit

/// A place the main window can show.
package enum Route: Hashable {
  /// A sidebar page, with whatever that page last had pushed or selected.
  case page(Destination)
  /// The Settings page, on this tab.
  case settings(SettingsTab)
  /// A service's own page: its sidebar row where it has one (`SidebarDestinations.page`),
  /// pushed on top of Integrations otherwise.
  case service(ServiceIdentifier)
}
