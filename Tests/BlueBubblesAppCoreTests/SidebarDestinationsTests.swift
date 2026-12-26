//  SidebarDestinationsTests
//  The Audit Log row is there while its feature is on, the selection survives its leaving,
//  and Settings' tabs are rows under Settings.

import BBBuiltIns
import BBServiceKit
import BlueBubblesAppCore
import Testing

@Suite("Sidebar destinations")
struct SidebarDestinationsTests {

  @Test("The audit log row is shown only when the feature is known to be on")
  func auditLogVisibility() {
    #expect(SidebarDestinations.visible(auditLogEnabled: true).contains(.auditLog))
    #expect(!SidebarDestinations.visible(auditLogEnabled: false).contains(.auditLog))
    // Unknown (no server running) is hidden, not shown: a row that appears on launch and
    // vanishes when the server reads its settings is worse than one that appears once.
    #expect(!SidebarDestinations.visible(auditLogEnabled: nil).contains(.auditLog))
  }

  @Test("Every other page is always there, in the declared order")
  func otherPagesAreFixed() {
    let hidden = SidebarDestinations.visible(auditLogEnabled: false)
    #expect(hidden == Destination.allCases.filter { $0 != .auditLog })
    let shown = SidebarDestinations.visible(auditLogEnabled: true)
    #expect(shown == Destination.allCases)
  }

  @Test("A selected page whose row leaves falls back to Home; one still present stays")
  func selectionFallsBackToHome() {
    let without = SidebarDestinations.visible(auditLogEnabled: false)
    #expect(SidebarDestinations.resolvedSelection(.auditLog, visible: without) == .home)
    #expect(SidebarDestinations.resolvedSelection(.logs, visible: without) == .logs)
    let with = SidebarDestinations.visible(auditLogEnabled: true)
    #expect(SidebarDestinations.resolvedSelection(.auditLog, visible: with) == .auditLog)
  }

  @Test("The Go menu lists every page but Settings, and the first nine have a digit")
  func menuPages() {
    for enabled in [true, false] {
      let visible = SidebarDestinations.visible(auditLogEnabled: enabled)
      let items = SidebarDestinations.menuPages(visible: visible)
      #expect(items.map(\.page) == visible.filter { $0 != .settings })
      #expect(items.compactMap(\.digit) == Array(1...9))
      #expect(items.prefix(9).allSatisfy { $0.digit != nil })
    }
  }

  @Test("Services run from getting connected to the full list")
  func servicesOrder() {
    let services = SidebarDestinations.sections(visible: Destination.allCases)
      .first { $0.group == .services }
    #expect(
      services?.destinations == [.connection, .firebase, .webhooks, .agents, .integrations])
  }

  @Test("Every group but Home's has a heading")
  func headings() {
    #expect(SidebarGroup.allCases.filter { $0.title == nil } == [.overview])
  }

  @Test("A link to a service with a row of its own opens that row")
  func servicePages() {
    let page = { (id: ServiceIdentifier, chosen: ServiceIdentifier?) in
      SidebarDestinations.page(for: id, connectionMethod: chosen)
    }
    let tailscale = BuiltInManifests.ID.proxyTailscale
    #expect(page(BuiltInManifests.ID.mcp, nil) == .agents)
    #expect(page(tailscale, tailscale) == .connection)
    // A method that is not the chosen one has no row: the row is the chosen one's.
    #expect(page(tailscale, BuiltInManifests.ID.proxyLAN) == nil)
    #expect(page(tailscale, nil) == nil)
    #expect(page(BuiltInManifests.ID.messageSearch, tailscale) == nil)
  }

  /// The shortcuts count the rows in `visible` order, so the headings must not reorder them:
  /// ⌘3 has to be the third row a person sees.
  @Test("Grouping keeps every visible row, once, in the order the shortcuts count")
  func sectionsKeepTheOrder() {
    for enabled in [true, false] {
      let visible = SidebarDestinations.visible(auditLogEnabled: enabled)
      let sections = SidebarDestinations.sections(visible: visible)
      #expect(sections.flatMap(\.destinations) == visible)
      #expect(sections.allSatisfy { !$0.destinations.isEmpty })
      #expect(sections.map(\.group) == SidebarGroup.allCases)
    }
  }

  @Test("A group whose rows have all left has no heading")
  func emptyGroupsAreLeftOut() {
    let sections = SidebarDestinations.sections(visible: [.home, .settings])
    #expect(sections.map(\.group) == [.overview, .application])
    #expect(SidebarDestinations.sections(visible: []).isEmpty)
  }

  @Test("Home opens the sidebar alone, and Settings closes it")
  func firstAndLast() {
    let sections = SidebarDestinations.sections(
      visible: SidebarDestinations.visible(auditLogEnabled: true))
    #expect(sections.first?.destinations == [.home])
    #expect(sections.first?.group.title == nil)
    #expect(sections.last?.destinations.last == .settings)
  }

  @Test("Settings' tabs are rows under Settings, and only while Settings is in front")
  func settingsTabsFollowTheSelection() {
    let sections = SidebarDestinations.sections(
      visible: SidebarDestinations.visible(auditLogEnabled: true))
    let items = { (selection: Destination) in
      sections.flatMap { SidebarDestinations.items(in: $0, selection: selection) }
    }
    // Anywhere else the sidebar is the pages and nothing more.
    #expect(items(.home) == Destination.allCases.map(SidebarItem.page))
    #expect(items(.integrations) == items(.home))
    // In Settings every tab follows the Settings row, in the tabs' own order.
    let open = items(.settings)
    #expect(open.prefix(Destination.allCases.count) == items(.home)[...])
    #expect(
      open.suffix(SettingsTab.allCases.count)
        == SettingsTab.allCases.map(SidebarItem.settingsTab)[...])
    #expect(open.count == Destination.allCases.count + SettingsTab.allCases.count)
  }

  @Test("In Settings the selected row is the tab; elsewhere it is the page")
  func selectedRow() {
    #expect(
      SidebarItem.selected(page: .settings, settingsTab: .security) == .settingsTab(.security))
    // The tab Settings was left on is remembered, and selects nothing while another page
    // is in front.
    #expect(SidebarItem.selected(page: .logs, settingsTab: .security) == .page(.logs))
  }

  @Test("A row goes where it says: a page to the page, a tab to Settings on that tab")
  func rowRoutes() {
    #expect(SidebarItem.page(.contacts).route == .page(.contacts))
    // The Settings row itself opens Settings on the tab it was left on.
    #expect(SidebarItem.page(.settings).route == .page(.settings))
    #expect(SidebarItem.settingsTab(.permissions).route == .settings(.permissions))
  }

  @Test("The destination's title and symbol are computed, not raw values")
  func titleAndSymbol() {
    #expect(Destination.auditLog.title == "Audit Log")
    #expect(!Destination.auditLog.symbol.isEmpty)
  }
}
