//  HomeCards
//  The summary cards on Home. Each one draws a value `HomeDashboard` has already decided;
//  none of them reads the server.

import BBAuth
import BBInterfaces
import BlueBubblesAppCore
import SwiftUI

// MARK: - Services

struct HomeServicesCard: View {
  /// Where the card's link goes; see `AppModel.navigate(to:)`.
  let navigate: @MainActor (Route) -> Void
  let rollup: HomeDashboard.ServiceRollup

  var body: some View {
    HomeCard(
      "Services", symbol: "square.stack.3d.up",
      destination: (Destination.integrations.title, { navigate(.page(.integrations)) })
    ) {
      if rollup.problems.isEmpty {
        Label(rollup.headline.capitalizedFirst, systemImage: "checkmark.circle.fill")
          .foregroundStyle(rollup.tone == .good ? StatusTone.good.tint : .secondary)
          .font(.callout)
      } else {
        ForEach(rollup.problems) { problem in
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: problem.line.symbol)
              .foregroundStyle(problem.tone.tint)
              .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
              Text(problem.name).font(.callout.weight(.medium))
              Text(problem.line.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
          .accessibilityElement(children: .combine)
        }
      }
      // What is meant to run and is up, while anything is still to come. Nil, and so no bar,
      // on a settled server; see `ServiceRollup.progress`. It moves when a COUNT moves, not
      // on every report; see the Home rules in `Sources/BlueBubblesApp/AGENTS.md`.
      if let progress = rollup.progress {
        ProgressView(value: progress)
          .progressViewStyle(.linear)
          .accessibilityLabel("Services running")
          .accessibilityValue(rollup.pendingSummary ?? "")
      }
      // Only when it says more than the line above it; see `ServiceRollup.footer`.
      if let footer = rollup.footer {
        Divider()
        Text(footer)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }
}

// MARK: - Delivery

struct HomeDeliveryCard: View {
  /// Where the card's link goes; see `AppModel.navigate(to:)`.
  let navigate: @MainActor (Route) -> Void
  let push: HomeDashboard.PushSummary?
  let webhooks: HomeDashboard.WebhookSummary
  /// To the minute; see `HomeDashboard.relative`.
  let now: Date

  var body: some View {
    HomeCard("Delivery", symbol: "paperplane") {
      HomeFigure(label: "Push devices", value: push.map { $0.devices.formatted() } ?? "-")
      if let recent = push?.mostRecent {
        HomeFigure(
          label: "Last active",
          value: "\(recent.name), \(HomeDashboard.relative(recent.at, to: now))")
      }
      HomeFigure(label: "Webhooks", value: webhooks.registered.formatted())
      if webhooks.failing > 0 {
        HomeFigure(
          label: "Failing", value: webhooks.failing.formatted(), tone: .attention)
      }
      HStack {
        Button("Firebase") { navigate(.page(.firebase)) }
        Button("Webhooks") { navigate(.page(.webhooks)) }
      }
      .controlSize(.small)
    }
  }
}

// MARK: - Security

struct HomeSecurityCard: View {
  /// Where the card's link goes; see `AppModel.navigate(to:)`.
  let navigate: @MainActor (Route) -> Void
  let snapshot: AccessControlSnapshot?
  /// Passed in rather than read here, so the chart's window is the one the page decided,
  /// and to the minute (`HomeDashboard.minute`), so the card is not a new value on every
  /// body.
  let now: Date

  private var buckets: [HomeDashboard.Bucket] {
    HomeDashboard.hourly(snapshot?.failures.map(\.at) ?? [], now: now)
  }

  var body: some View {
    let buckets = buckets
    let total = buckets.reduce(0) { $0 + $1.count }
    HomeCard(
      "Security", symbol: "lock.shield",
      destination: ("Security", { navigate(.settings(.security)) })
    ) {
      HomeFigure(
        label: "Blocked addresses",
        value: snapshot.map { $0.blocked.count.formatted() } ?? "-",
        tone: (snapshot?.blocked.isEmpty ?? true) ? nil : .attention)
      HomeFigure(
        label: "Failed sign-ins, last 24 hours",
        value: snapshot == nil ? "-" : total.formatted(),
        tone: total > 0 ? .attention : nil)
      HomeFailedSignInsBars(buckets: buckets, total: total).equatable()
    }
  }
}

/// The last day's failed sign-ins, an hour a bar.
///
/// Drawn from shapes and NOT a `Chart`. A Swift Charts chart that draws anything holds
/// a large block of graphics memory for as long as the window around it is redrawing (a
/// resize, any card changing), whatever its size and however little it draws, and this
/// card is on Basic, which is the Home most people leave open. Twenty-four rectangles
/// cost nothing. `Equatable`, so it is rebuilt when the buckets move (a failure, or the
/// hour) and not whenever the card above it is re-evaluated.
private struct HomeFailedSignInsBars: View, Equatable {
  let buckets: [HomeDashboard.Bucket]
  let total: Int

  var body: some View {
    VStack(spacing: Self.labelSpacing) {
      HStack(alignment: .bottom, spacing: Self.barSpacing) {
        ForEach(HomeDashboard.bars(buckets)) { bar in
          // An empty hour keeps a stub, so a quiet day reads as twenty-four hours with
          // nothing in them rather than as a chart that failed to load.
          RoundedRectangle(cornerRadius: Self.barCornerRadius, style: .continuous)
            .fill(
              bar.fraction > 0
                ? AnyShapeStyle(StatusTone.attention.tint.gradient) : AnyShapeStyle(.quaternary)
            )
            .frame(maxWidth: .infinity)
            .frame(height: max(Self.stubHeight, bar.fraction * Self.barAreaHeight))
        }
      }
      .frame(height: Self.barAreaHeight, alignment: .bottom)
      // Four labels in four equal parts, so each starts under the bar it names.
      HStack(spacing: 0) {
        ForEach(HomeDashboard.marks(buckets, every: Self.hoursPerLabel)) { bucket in
          Text(bucket.start, format: .dateTime.hour())
            .font(.caption2)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
    .chartFrame(height: 64)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Failed sign-ins by hour")
    .accessibilityValue("\(total.counted("failed sign-in")) in the last 24 hours")
  }

  private static let barAreaHeight: CGFloat = 44
  private static let stubHeight: CGFloat = 2
  private static let barSpacing: CGFloat = 3
  /// Visibly rounded at a bar's usual width, as the bars of a chart are.
  private static let barCornerRadius: CGFloat = 3
  private static let labelSpacing: CGFloat = 5
  private static let hoursPerLabel = 6
}

// MARK: - Scheduled messages

struct HomeScheduleCard: View {
  /// Where the card's link goes; see `AppModel.navigate(to:)`.
  let navigate: @MainActor (Route) -> Void
  let summary: HomeDashboard.ScheduleSummary?
  /// To the minute; see `HomeDashboard.relative`.
  let now: Date

  var body: some View {
    HomeCard(
      "Scheduled", symbol: "clock",
      destination: ("Scheduled", { navigate(.page(.scheduled)) })
    ) {
      HomeFigure(label: "Pending", value: summary.map { $0.pending.formatted() } ?? "-")
      HomeFigure(
        label: "Next send",
        value: summary?.nextDue.map { HomeDashboard.relative($0, to: now) } ?? "-")
      if let failed = summary?.failed, failed > 0 {
        HomeFigure(label: "Failed", value: failed.formatted(), tone: .problem)
      }
    }
  }
}

// MARK: - Library

/// What is in `chat.db`: the four totals, attachments by kind, and chats by service.
struct HomeLibraryCard: View {
  let totals: AdminInterface.Totals?
  let media: HomeDashboard.MediaBreakdown?
  let chats: ChatInterface.ChatCounts?

  private func number(_ value: Int?) -> String { value?.formatted() ?? "-" }

  var body: some View {
    HomeCard("Messages database", symbol: "tray.full") {
      Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
        GridRow {
          HomeFigure(label: "Messages", value: number(totals?.messages))
          HomeFigure(label: "Chats", value: number(totals?.chats))
        }
        GridRow {
          HomeFigure(label: "Handles", value: number(totals?.handles))
          HomeFigure(label: "Attachments", value: number(totals?.attachments))
        }
        if let media {
          Divider().gridCellColumns(2)
          GridRow {
            HomeFigure(label: "Pictures", value: media.images.formatted())
            HomeFigure(label: "Videos", value: media.videos.formatted())
          }
          GridRow {
            HomeFigure(label: "Audio", value: media.audio.formatted())
            HomeFigure(label: "Locations", value: media.locations.formatted())
          }
        }
        if let chats, !chats.breakdown.isEmpty {
          Divider().gridCellColumns(2)
          // Sorted by size so the service most chats are on reads first, and by name after
          // that so equal counts do not swap places between reads.
          let services = chats.breakdown.sorted {
            $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key
          }
          ForEach(services, id: \.key) { service, count in
            GridRow {
              HomeFigure(label: "\(service) chats", value: count.formatted())
                .gridCellColumns(2)
            }
          }
        }
      }
    }
  }
}
