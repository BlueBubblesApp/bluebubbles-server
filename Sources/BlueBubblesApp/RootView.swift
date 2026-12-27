//  RootView
//  The split-view shell and its sidebar.
//
//  The sidebar mirrors the routes the Electron UI had, so someone moving between the two is
//  not relearning where things live. See `docs/agents/architecture.md`.

import AppKit
import BlueBubblesAppCore
import SwiftUI

struct RootView: View {

  /// The main window's scene id. Shared by the scene, the menu bar and the Go menu so all
  /// three open the one window rather than racing to create a second.
  static let windowID = "main"

  let model: AppModel

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    NavigationSplitView {
      // Plain tagged rows with an OPTIONAL selection binding.
      //
      // Two separate things had to be true, which is why fixing one at a time kept
      // failing. `NavigationLink(value:)` in a split-view sidebar drives the detail
      // column itself and does NOT reliably write through a `selection:` binding, so
      // the row highlighted while `model.selection` never moved, and the detail column,
      // which switches on that value, never re-rendered. And `List(selection:)` on macOS
      // takes `Binding<SelectionValue?>`; handing it the non-optional `$model.selection`
      // compiles against another overload and silently does nothing.
      //
      // So: no link, an optional binding, and tags of the matching optional type.
      List(selection: selectionBinding) {
        // `id: \.self` is load-bearing, and stays even though `Destination.ID` is `Self`
        // today and would give the same answer.
        //
        // A row's selection value comes from the ForEach IDENTITY, not from `.tag()`, and the
        // binding here is `SidebarItem?`. With a `String` identity the two types never match and
        // SwiftUI silently writes nothing: the row highlights, because that is the list's own
        // visual selection, and the setter is never called. Spelling the identity out means a
        // change to the `Identifiable` conformance cannot quietly break the sidebar.
        // The VISIBLE rows, not every case: the Audit Log row is there only while the feature is
        // on. `SidebarDestinations` is the rule, and the headings they sit under.
        ForEach(SidebarDestinations.sections(visible: model.visibleDestinations)) { section in
          // Never collapsible: a folded heading can hide the selected page, and the detail
          // column would then show a page the sidebar does not.
          let items = SidebarDestinations.items(in: section, selection: model.selection)
          if let title = section.group.title {
            Section(title) { rows(items) }.collapsible(false)
          } else {
            Section { rows(items) }.collapsible(false)
          }
        }
      }
      // Settings' tabs slide in under it and away again, rather than the rows below them
      // jumping eight rows down.
      .animation(
        reduceMotion ? nil : Motion.arrival, value: model.selection == .settings
      )
      // A page whose row has just left cannot stay selected: the detail column would show a
      // page the sidebar no longer names. Home is where it goes; see `SidebarDestinations`.
      .onChange(of: model.visibleDestinations) { _, visible in
        model.navigate(
          to: .page(SidebarDestinations.resolvedSelection(model.selection, visible: visible)))
      }
      .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
      // Pinned rather than a first row in the list, for the same reason the status strip
      // is: a row scrolls away and is selectable, and the brand is neither a place you can
      // go nor something that should disappear when the list is long.
      .sidebarBar(edge: .top) { BrandHeader() }
      .sidebarBar(edge: .bottom) {
        // Two strips, and the order matters: work in flight grows UPWARD from the server
        // row, so the Start/Stop button never moves because a download started.
        VStack(alignment: .leading, spacing: 0) {
          BackgroundActivityList(activities: { model.backgroundActivities })
          ServerStatusBar(model: model)
        }
      }
    } detail: {
      // NO NavigationStack here, and that is the fix rather than a simplification.
      //
      // Wrapping the whole detail column in one broke the sidebar: a
      // `NavigationLink(value:)` in a split-view sidebar is meant to drive the detail
      // column, and with a stack in the way the stack consumed the value instead,
      // looking for a `navigationDestination` it did not have. The rows highlighted and
      // the page never changed, with no error anywhere.
      //
      // The stack belongs to the ONE page that pushes anything (Integrations) and
      // lives inside it. Everything else is a plain view, which is what the split view
      // expects.
      detail
        // Each page arrives (`Motion`), over a background that does not: a page fading in
        // with nothing behind it shows the desktop through the detail column for as long
        // as the fade lasts. The same fill `TablePage` paints for itself.
        .arrives(as: model.selection)
        .background(Color(nsColor: .windowBackgroundColor))
        // The page is the title. The product is named once, by `BrandHeader` at the top
        // of the sidebar; naming it here as well puts "BlueBubbles" twice in the window's
        // top left corner and leaves every page without a title of its own. Integrations
        // replaces it when it pushes a service page, which is correct: at that point the
        // service IS where you are.
        .navigationTitle(model.selection.title)
        .toolbar {
          // Separation from the page content, as its own item. NOT padding on the
          // button after it: padding widens that item's frame, so its glyph shifts
          // right while the next glyph does not move, and the gaps come out uneven. A
          // spacer item takes the room without touching how the icons are laid out.
          ToolbarItem(placement: .primaryAction) {
            Spacer().frame(width: 8)
          }
          // Documentation, Discord, Donate: the three places a user leaves the app
          // for, behind ONE button. The toolbar is the page's, and three buttons that
          // are the same on every page take three buttons' room from it on every page.
          // Ahead of the bell so the
          // bell stays the rightmost thing: it is the only one that ever changes, and a
          // control that acquires a badge should not move because of what sits beside it.
          ToolbarItem(placement: .primaryAction) {
            CommunityLinks()
          }
          // Notifications are not a place you go, they are something that happens
          // to you, so a bell you can glance at and dismiss beats a page you have
          // to navigate to and navigate back from. It also means an alert raised
          // while you are mid-task does not cost you your place.
          // Only while something is happening: a spinner that is always there is one
          // nobody looks at. Ahead of the bell for the same reason the links are: the
          // bell stays rightmost.
          ToolbarItem(placement: .primaryAction) {
            BackgroundActivityIndicator(
              activities: { model.backgroundActivities },
              connectionActivity: { model.connectionActivity })
          }
          ToolbarItem(placement: .primaryAction) {
            NotificationBell(model: model)
          }
        }
    }
    // Adoption first, and exclusively. Two sheets cannot both present, and this one has to
    // win: `OnboardingView` reads live permission and settings state, which does not exist
    // until the server is built, and the whole point of `.migrationRequired` is that it
    // has deliberately NOT been built.
    .sheet(isPresented: Bindable(model.migration).isPresented) {
      MigrationView(model: model)
        .interactiveDismissDisabled(true)
    }
    .sheet(isPresented: Bindable(model.onboarding).isPresented) {
      OnboardingView(model: model)
        .interactiveDismissDisabled(true)
    }
    .task(id: model.phase) {
      // Once the server is RUNNING, not merely once the app has opened.
      //
      // A bare `.task` would race `model.start()`, so the walkthrough could appear over a
      // server that has not been built, and its permission step would read nothing.
      // Keying on the phase also keeps it from
      // fighting the adoption sheet: a server that has not started because an upgrade is
      // waiting is not a server anyone should be walked through configuring.
      guard model.phase.isRunning, !model.onboarding.isComplete else { return }
      model.onboarding.present()
    }
  }

  /// Selection as SwiftUI wants it on macOS: optional, so "nothing selected" is
  /// representable.
  ///
  /// A nil is ignored rather than stored: the detail column always shows a page, and there
  /// is no empty state to fall into.
  private var selectionBinding: Binding<SidebarItem?> {
    Binding(
      // In Settings the selected row is the tab; see `SidebarItem.selected`.
      get: { SidebarItem.selected(page: model.selection, settingsTab: model.settingsTab) },
      set: { newValue in
        guard let newValue else { return }
        model.navigate(to: newValue.route)
      }
    )
  }

  /// One heading's rows.
  ///
  /// `id: \.self` is load-bearing; see the comment on the list.
  private func rows(_ items: [SidebarItem]) -> some View {
    ForEach(items, id: \.self) { item in
      switch item {
      case .page(let destination):
        Label(destination.title, systemImage: destination.symbol)
          .badge(badge(for: destination) ?? 0)
      case .settingsTab(let tab):
        // Set in from the page rows, so the tabs read as belonging to the row above them.
        Label(tab.title, systemImage: tab.symbol)
          .padding(.leading, Self.childIndent)
          .badge(tab == .permissions ? model.permissions.unsatisfiedRequiredCount : 0)
      }
    }
  }

  /// How far a tab's row is set in from a page's.
  private static let childIndent: CGFloat = 16

  /// Counts that matter at a glance. Zero renders nothing: SwiftUI hides a `0` badge,
  /// which is what we want: a permanent `0` trains people to ignore the badge entirely.
  private func badge(for destination: Destination) -> Int? {
    switch destination {
    // Permissions is a settings tab, so its count rides on the sidebar row that can
    // actually reach it. Losing the count entirely would remove the only prompt telling
    // someone a required grant is missing. In Settings the Permissions row is on screen
    // and carries the count itself, and one count is not shown twice.
    case .settings:
      model.selection != .settings && model.permissions.unsatisfiedRequiredCount > 0
        ? model.permissions.unsatisfiedRequiredCount : nil
    default:
      nil
    }
  }

  @ViewBuilder
  private var detail: some View {
    switch model.selection {
    case .home: HomeView(model: model)
    case .contacts: ContactsView(model: model)
    case .scheduled: ScheduledMessagesView(model: model)
    case .connection: ConnectionMethodView(model: model)
    case .firebase: FirebaseView(model: model)
    case .webhooks: WebhooksView(model: model)
    case .agents: AgentsView(model: model)
    case .integrations: IntegrationsView(model: model)
    case .logs: LogsView(logs: model.logs)
    case .auditLog: AuditLogView(model: model)
    case .guides: GuidesView(model: model)
    case .settings: SettingsView(model: model)
    }
  }
}

/// The persistent server state strip at the foot of the sidebar.
///
/// Always visible, on every page. Whether the server is actually running is the one fact that
/// makes sense of everything else on screen, and hiding it on a Home tab means reading a page
/// of empty tables before realizing nothing is running.
struct ServerStatusBar: View {

  let model: AppModel

  var body: some View {
    // No rule above it: the sidebar is one surface, and the strip is set apart by where it
    // is, not by a line across it.
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        StatusDot(tone: model.phase.tone, label: model.phase.label)
        Spacer()
        // What it says and does is the phase's (`ServerPhase.primaryAction`), shared with
        // the menu bar and `ServerStoppedNotice`: in `.migrationRequired` it re-opens the
        // sheet you closed, because starting is exactly what has been refused.
        let action = model.phase.primaryAction
        Button(action.title(in: .sidebar)) {
          Task { await model.performPrimaryAction() }
        }
        .disabled(model.phase.isBusy)
        .controlSize(.small)
        // Prominent only for an action that brings the server up; Stop is offered
        // quietly (`ServerPrimaryAction.isProminent`). On the sidebar's own glass, not
        // in a card; see `prominentGlassButton`.
        .prominentGlassButton(when: action.isProminent)
      }
      // WHAT startup is doing, under "Starting…". A single opaque phase covers opening two
      // databases, probing the Messages schema and bringing a dozen services up, and on a
      // slow Mac that is minutes of a label that never changes: reported as "no indication
      // of what was going on". See `StartupStage`.
      if let stage = model.startupStage {
        Text(stage.label)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
          .help(stage.label)
      }
      if case .failed(let reason) = model.phase {
        Text(reason)
          .font(.caption)
          .foregroundStyle(StatusTone.problem.tint)
          // Truncated in the strip but selectable and complete in the tooltip: the
          // full text of a startup failure is usually the whole diagnosis.
          .lineLimit(2)
          .help(reason)
      }
      // A connection method that has GIVEN UP. Work still in progress belongs to
      // `BackgroundActivityList` above this strip; what is left here is the state a
      // running server can be in that "Running" alone would misrepresent: reachable by
      // nobody, with nothing still trying.
      if case .failed(_, let reason) = model.connectionActivity {
        HStack(spacing: 6) {
          Image(systemName: "xmark.circle.fill").foregroundStyle(StatusTone.problem.tint)
          Text(reason)
            .font(.caption)
            .foregroundStyle(StatusTone.problem.tint)
            .lineLimit(2)
            .help(reason)
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.top, 6)
    .padding(.bottom, 10)
  }
}

/// A strip pinned to an end of the sidebar's list, which the list scrolls under.
///
/// The list IS longer than the sidebar at times: in Settings its tabs are rows too, and at
/// a short window they pass under the status strip. A plain inset draws them straight
/// through the strip's text. macOS 26 has a bar for this, which fades what scrolls under
/// it; below that the strip gets the bar material as a backing.
private struct SidebarBar<Bar: View>: ViewModifier {
  let edge: VerticalEdge
  @ViewBuilder let bar: () -> Bar

  func body(content: Content) -> some View {
    if #available(macOS 26.0, *) {
      content.safeAreaBar(edge: edge, spacing: 0) { bar() }
    } else {
      content.safeAreaInset(edge: edge, spacing: 0) { bar().background(.bar) }
    }
  }
}

extension View {
  fileprivate func sidebarBar<Bar: View>(
    edge: VerticalEdge, @ViewBuilder _ bar: @escaping () -> Bar
  ) -> some View {
    modifier(SidebarBar(edge: edge, bar: bar))
  }
}

/// The menu-bar menu. Deliberately small: status, the two things worth doing without opening
/// a window, and a way in.
struct MenuBarContent: View {

  let model: AppModel
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Text("BlueBubbles: \(model.phase.label)")

    if model.alerts.unreadCount > 0 {
      Text(model.alerts.unreadCount.counted("notification"))
    }

    Divider()

    Button("Open BlueBubbles") {
      openWindow(id: RootView.windowID)
      NSApplication.shared.activate(ignoringOtherApps: true)
    }

    // The sidebar button's decision (`ServerPhase.primaryAction`). In `.migrationRequired`
    // the sheet it re-opens is on the main window, so the window comes first; a headless
    // launch never reaches this phase at all.
    Button(model.phase.primaryAction.title(in: .menuBar)) {
      if model.phase.primaryAction == .finishSetup {
        openWindow(id: RootView.windowID)
        NSApplication.shared.activate(ignoringOtherApps: true)
      }
      Task { await model.performPrimaryAction() }
    }
    .disabled(model.phase.isBusy)

    Divider()

    // The two things people want from a menu-bar server without opening a window: the
    // address to paste into a client, and the log when something is wrong. Both were only
    // reachable by opening the window and navigating, which is most of a menu bar's point
    // gone. The address is followed on the model (see `AddressObservation.swift`) so this
    // menu has nothing to read and nothing to wait for.
    Button("Copy Server Address") {
      Pasteboard.copy(model.addressToShare)
    }
    // Nothing published yet, nothing listening, or no server. Copying an empty string looks
    // like it worked and pastes nothing, which is the failure `CopyableValue` avoids too.
    .disabled(model.addressToShare.isEmpty)

    Button("Open Logs") {
      openWindow(id: RootView.windowID)
      NSApplication.shared.activate(ignoringOtherApps: true)
      model.navigate(to: .page(.logs))
    }

    Divider()

    // Through the delegate, like every other way out: its shutdown is the one with a
    // deadline and the sweep for abandoned daemons. See `AppTermination`.
    Button("Quit BlueBubbles") { AppTermination.quit() }
      .keyboardShortcut("q")
  }
}
