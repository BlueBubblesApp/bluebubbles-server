//  HomeView
//  The server at a glance: whether it is healthy, who it is serving, and what it holds.
//
//  A dashboard, not a page of its own content: every card summarizes state another page owns
//  in full, and carries the button to that page. What each summary SAYS is decided in
//  `HomeDashboard`, off the view, where it can be tested. What it has READ is `HomeModel`,
//  off the view so a visit shows what the last one read rather than reading it all again,
//  and a card whose first read is still in flight is a `Skeleton` of itself rather than a
//  spinner of another height.
//
//  Two depths, picked in the toolbar (`HomeModel.Detail`). Basic is the status header and
//  the summary cards; Advanced adds the Messages and Server sections, which are the charts and
//  the reads behind them. A section that is not on screen has no `.reloads` task, so Basic
//  never reads `chat.db` for a chart nobody is looking at.

import BBInterfaces
import BBServiceKit
import BBSettings
import BlueBubblesAppCore
import BlueBubblesServerCore
import SwiftUI

struct HomeView: View {

  let model: AppModel
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// Cards a header cell can scroll to.
  private enum Anchor: Hashable { case services }

  /// What this visit reads for; see `HomeModel.Visit`.
  private var visit: HomeModel.Visit {
    HomeModel.Visit(
      phase: model.phase,
      pushDevices: model.tableVersions.pushDevices,
      webhooks: model.webhooks.registrationsVersion)
  }

  var body: some View {
    @Bindable var home = model.home
    let glance = home.glance
    let placeholder = HomeModel.Glance.sample
    let rollup = self.rollup
    // To the minute, never `.now` in a card's inputs; see `HomeDashboard.minute`.
    let now = HomeDashboard.minute(model.metrics.snapshot?.at ?? .now)
    SettingsPage { proxy in
      // First, always: the state, what decides whether it is healthy, and the address.
      // While the server comes up its headline is the step it is on (`HomeDashboard.headline`).
      HomeStatusHeader(
        model: model, rollup: rollup, showsServices: showsServices, now: now,
        showServices: {
          withAnimation(reduceMotion ? nil : .easeInOut) {
            proxy.scrollTo(Anchor.services, anchor: .top)
          }
        })

      // Idle or stopped, not failed: a failure is the first attention item, and says more.
      if model.phase == .idle || model.phase == .migrationRequired {
        ServerStoppedNotice(
          server: model.serverControl, placement: .card, purpose: "see what it is doing")
      }

      ForEach(attention) { item in
        HomeAttentionRow(model: model, item: item)
      }

      if home.detail == .advanced {
        HomeActivitySection(model: model, now: now)

        HomeServerSection(model: model)
      }

      // Two columns from about 800 points, one below that, each card as tall as what it
      // holds (`MasonryColumns`). The three cards that read the glance are skeletons until
      // their own values land; the other two draw state the model follows from the server's
      // streams, which seeds within a sample of the server running and renders `-` until
      // then.
      MasonryColumns(minimumColumnWidth: 380, spacing: 16) {
        HomeServicesCard(navigate: model.navigate(to:), rollup: rollup).id(Anchor.services)
        HomeSecurityCard(
          navigate: model.navigate(to:), snapshot: model.accessControl.snapshot, now: now)
        Skeleton(
          value: glance, placeholder: placeholder, isLoading: home.isLoading(.delivery),
          subject: "delivery"
        ) { glance in
          HomeDeliveryCard(
            navigate: model.navigate(to:),
            push: glance.push,
            webhooks: HomeDashboard.webhooks(
              registered: glance.webhooksRegistered, deliveries: model.webhooks.deliveries),
            now: now)
        }
        Skeleton(
          value: glance, placeholder: placeholder, isLoading: home.isLoading(.schedule),
          subject: "scheduled messages"
        ) { glance in
          HomeScheduleCard(navigate: model.navigate(to:), summary: glance.schedule, now: now)
        }
        Skeleton(
          value: glance, placeholder: placeholder, isLoading: home.isLoading(.library),
          subject: "the messages database"
        ) { glance in
          HomeLibraryCard(totals: glance.totals, media: glance.media, chats: glance.chats)
        }
      }
    }
    .toolbar {
      Picker("Detail", selection: $home.detail) {
        ForEach(HomeModel.Detail.allCases) { detail in
          Text(detail.title).tag(detail)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .help("Advanced adds the message activity and server history charts")

      // How old what the page shows is, where someone deciding whether to press Refresh
      // is already looking. A plain string to the minute (`HomeDashboard.relative`), and
      // NOT `Text(_, style: .relative)`: that is a timer that redraws once a second, and on
      // macOS 26 the toolbar it sits in is glass, so it would be a glass re-render a second
      // for as long as Home is open.
      if model.phase.isRunning, let readAt = home.glanceReadAt {
        ToolbarCaption("Updated \(HomeDashboard.relative(readAt, to: now))")
      }
      Button {
        Task { await home.refresh() }
      } label: {
        Label("Refresh", systemImage: "arrow.clockwise")
      }
      .help("Read the counts, activity and history again now")
      .disabled(!model.phase.isRunning || home.isRefreshing)
    }
    .task(id: visit) { await home.load(for: visit) }
  }

  /// Whether the Services cell has anything to count: once the server is up, and while it
  /// comes up as soon as the registry has published its first snapshot, which is when "how
  /// many are still waiting" is most worth answering.
  private var showsServices: Bool {
    model.phase.isRunning || (model.phase.isComingUp && !model.serviceState.healths.isEmpty)
  }

  private var rollup: HomeDashboard.ServiceRollup {
    HomeDashboard.rollup(model.serviceState.healths) {
      IntegrationCatalog.manifest($0)?.name ?? $0.rawValue
    }
  }

  private var attention: [HomeDashboard.AttentionItem] {
    let failure: String? = if case .failed(let reason) = model.phase { reason } else { nil }
    return HomeDashboard.attention(
      startupFailure: failure,
      missingPermissions: model.permissions.unsatisfiedRequiredCount,
      unreadAlerts: model.alerts.unreadCount,
      latestUnreadAlert: model.alerts.items.first { $0.readAt == nil }?.title,
      availableVersion: model.updater.availableVersion)
  }
}

/// One thing the person has to act on, with the button that acts on it.
private struct HomeAttentionRow: View {
  let model: AppModel
  let item: HomeDashboard.AttentionItem

  var body: some View {
    switch item {
    case .startupFailed(let reason):
      ContentCard {
        VStack(alignment: .leading, spacing: 6) {
          Label("The server did not start", systemImage: "xmark.octagon.fill")
            .font(.headline)
            .foregroundStyle(StatusTone.problem.tint)
          // Selectable: the first thing anyone does with a startup error
          // is paste it into an issue.
          Text(reason)
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)
        }
      }

    case .permissionsMissing(let count):
      row(
        "\(count.counted("required permission")) missing",
        symbol: "exclamationmark.triangle.fill", color: StatusTone.attention.tint
      ) {
        // A button, not the words "open Permissions": Permissions is a settings tab, not a
        // sidebar page, so telling someone to go and find it names a place that is not
        // there.
        Button("Open Permissions") { model.navigate(to: .settings(.permissions)) }
      }

    case .unreadAlerts(let count, let latest):
      row(
        latest.map { "\(count.counted("unread alert")): \($0)" }
          ?? count.counted("unread alert"),
        symbol: "bell.badge.fill", color: StatusTone.attention.tint
      ) {
        Button("Show Alerts") { model.alerts.isDrawerPresented = true }
      }

    case .updateAvailable(let version):
      // What a scheduled check found and Sparkle chose not to interrupt with; see
      // `SparkleUpdater`'s gentle reminders. The button brings Sparkle's window forward,
      // where the notes and the Skip option are, rather than installing from here.
      row(
        "BlueBubbles \(version) is available",
        symbol: "arrow.down.circle.fill", color: .blue
      ) {
        Button("Install Update") { model.updater.checkForUpdates() }
      }
    }
  }

  private func row<Action: View>(
    _ text: String, symbol: String, color: Color, @ViewBuilder action: () -> Action
  ) -> some View {
    ContentCard {
      HStack {
        Label(text, systemImage: symbol)
          .foregroundStyle(color)
          .lineLimit(2)
        Spacer()
        action()
      }
    }
  }
}
