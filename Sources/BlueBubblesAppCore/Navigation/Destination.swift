//  Destination
//  The sidebar's pages: where the main window can go.
//
//  Beside `Route` and `SettingsTabs` rather than in `RootView.swift`, because the window is
//  not the only thing that names one: an alert's remedy, the Go menu and `navigate(to:)` all
//  do, and `SidebarDestinations` decides over it where a test can reach it.

/// The sidebar's pages. No raw value: the case is the identity, and the title is a label
/// that can be reworded without renaming anything hashed or navigated by.
package enum Destination: CaseIterable, Identifiable, Hashable {
  case home
  case contacts
  case scheduled
  case webhooks
  case integrations
  /// Push setup. Named for the service rather than for "Notifications", which is already
  /// the alerts drawer below: two sidebar rows called the same thing would be worse than
  /// naming the vendor.
  ///
  /// The registered devices are a sub-page of this one (`FirebaseDetail`), not a row of
  /// their own: the push registrations are meaningless until Firebase is set up, and the
  /// token-auth enrollment list beside them is empty on every default install.
  case firebase
  case logs
  /// The server's account of itself. The one row that comes and goes: shown only while the
  /// audit log is switched on, by `SidebarDestinations`, because a row for a feature that
  /// ships off would otherwise be an empty table on every install.
  case auditLog
  /// Not a docs link: it reads live state, because every question it answers is about THIS
  /// machine.
  case guides
  case settings

  package var id: Self { self }

  package var title: String {
    switch self {
    case .home: "Home"
    case .contacts: "Contacts"
    case .scheduled: "Scheduled"
    case .webhooks: "API & Webhooks"
    case .integrations: "Integrations"
    case .firebase: "Firebase"
    case .logs: "Logs"
    case .auditLog: "Audit Log"
    case .guides: "Guides"
    case .settings: "Settings"
    }
  }

  package var symbol: String {
    switch self {
    case .home: "house"
    case .contacts: "person.crop.circle"
    case .scheduled: "clock"
    case .webhooks: "network"
    case .integrations: "puzzlepiece.extension"
    case .firebase: "bell.badge"
    case .logs: "doc.plaintext"
    case .auditLog: "list.bullet.rectangle.portrait"
    case .guides: "book"
    case .settings: "gearshape"
    }
  }
}
