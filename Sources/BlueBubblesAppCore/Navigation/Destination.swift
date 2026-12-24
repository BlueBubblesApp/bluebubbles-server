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
  /// The page of whichever connection method is chosen, with a picker to choose another.
  /// Named for the job rather than the service, because the row is there before one is chosen.
  case connection
  /// Push setup. Named for the service rather than for "Notifications", which is already
  /// the alerts drawer below: two sidebar rows called the same thing would be worse than
  /// naming the vendor.
  ///
  /// The registered devices are a sub-page of this one (`FirebaseDetail`), not a row of
  /// their own: the push registrations are meaningless until Firebase is set up, and the
  /// token-auth enrollment list beside them is empty on every default install.
  case firebase
  case webhooks
  /// The MCP Server's own page. A row beside its Integrations entry, because it is somewhere
  /// people come back to: to add a token, or to see what an assistant may do.
  case agents
  /// Every service, these included. Last of its group, as the place to find the rest.
  case integrations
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
    case .connection: "Connection Method"
    case .firebase: "Firebase"
    case .webhooks: "API & Webhooks"
    case .agents: "Agent & MCP"
    case .integrations: "All Integrations"
    case .logs: "Logs"
    case .auditLog: "Audit Log"
    case .guides: "Guides"
    case .settings: "Settings"
    }
  }

  /// The heading this page sits under in the sidebar; see `SidebarGroup`.
  package var group: SidebarGroup {
    switch self {
    case .home: .overview
    case .contacts, .scheduled: .messaging
    case .connection, .firebase, .webhooks, .agents, .integrations: .services
    case .logs, .auditLog: .diagnostics
    case .guides, .settings: .application
    }
  }

  package var symbol: String {
    switch self {
    case .home: "house"
    case .contacts: "person.crop.circle"
    case .scheduled: "clock"
    case .connection: "antenna.radiowaves.left.and.right"
    case .firebase: "bell.badge"
    case .webhooks: "network"
    case .agents: "brain"
    case .integrations: "puzzlepiece.extension"
    case .logs: "doc.plaintext"
    case .auditLog: "list.bullet.rectangle.portrait"
    case .guides: "book"
    case .settings: "gearshape"
    }
  }
}

/// The sidebar's headings, in the order they are drawn.
///
/// A dozen rows in one run read as a list to scan from the top every time; grouped, a person
/// looks for the heading and then among two or three. The declared order of `Destination`
/// already runs group by group, and `SidebarDestinations.sections(visible:)` keeps it, so
/// the rows are in the order ⌘1 to ⌘9 count them.
package enum SidebarGroup: CaseIterable, Hashable {
  /// Home, alone and first: where the window opens.
  case overview
  case messaging
  case services
  case diagnostics
  /// The app itself: its guides and its settings. Last, as the place a person goes least.
  case application

  /// The heading, or nil for Home, which stands alone at the top. Every group below it has
  /// one: without it the rows sit under the group above, past a gap that looks like a mistake.
  package var title: String? {
    switch self {
    case .overview: nil
    case .messaging: "Messaging"
    case .services: "Services"
    case .diagnostics: "Diagnostics"
    case .application: "App"
    }
  }
}
