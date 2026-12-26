//  HomeActivitySection
//  How messages have been moving: per day, by service, by hour of the week, through which
//  conversations, and which conversations are new.
//
//  The one part of Home whose content IS a read, so it goes through `ScreenModel` and says
//  when that read failed, where the tiles above it render `-`. It is a read of `chat.db`
//  bounded by the chosen range; see `ActivityReads.swift` for what it costs,
//  which is why the screen and the range live on `HomeModel` rather than here: a visit
//  inside `HomeModel.maximumAge` draws what the last one read. While the first read is in
//  flight the section is a `Skeleton` of its own layout, so the cards land where the
//  skeleton was rather than under a spinner.

import BBIMessage
import BBInterfaces
import BlueBubblesAppCore
import Charts
import SwiftUI

/// What the section draws, read in one go so the chart and the list never describe two
/// different moments.
struct HomeActivity: Sendable, Equatable {
  let flow: MessageFlow
  let chats: [ActivityReads.ChatActivity]
  let newChats: [ActivityReads.NewChat]
  /// Contact names by address, for labeling the chats. Empty when contact access was never
  /// granted, in which case every chat is labeled by its address, as it would be anyway.
  let contactNames: [String: String]

  /// The placeholder the section draws, built once; see `HomeModel.Glance.sample`.
  @MainActor static let sample = placeholder(now: .now)

  /// What the skeleton is drawn from: a month of days with something in every one (so the
  /// comparison tiles have a baseline and a busiest day exists), a full heatmap, and five
  /// conversations in each list. Names are generic and the identifiers name nobody.
  static func placeholder(now: Date) -> HomeActivity {
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: now)
    let days = (0..<30).reversed().map { back in
      MessageFlow.Day(
        start: calendar.date(byAdding: .day, value: -back, to: today) ?? today,
        sent: 8 + (back * 7) % 13,
        received: 11 + (back * 5) % 17,
        byService: ["iMessage": 15 + (back * 3) % 20, "SMS": 4 + back % 5])
    }
    let heatmap = (0..<7).map { weekday in (0..<24).map { hour in (weekday * 3 + hour) % 9 } }
    let chats = (1...5).map { index in
      ActivityReads.ChatActivity(
        chatRowID: Int64(index), guid: "any;-;conversation-\(index)",
        displayName: "Conversation", participants: [], isGroup: index.isMultiple(of: 2),
        count: 260 - index * 40)
    }
    let newChats = (1...5).map { index in
      ActivityReads.NewChat(
        chatRowID: Int64(10 + index), guid: "any;-;new-conversation-\(index)",
        displayName: "Conversation", participants: [], isGroup: index.isMultiple(of: 3),
        started: now.addingTimeInterval(-Double(index) * 86_400), count: 40 - index * 6)
    }
    return HomeActivity(
      flow: MessageFlow(days: days, heatmap: heatmap), chats: chats, newChats: newChats,
      contactNames: [:])
  }
}

struct HomeActivitySection: View {

  let model: AppModel
  /// The page's clock reading, to the minute (`HomeDashboard.minute`), for the ages in the
  /// new-conversations card. Handed in rather than read here, so the section is the same
  /// value for a minute.
  let now: Date

  /// What re-reads the section: the range, and a new message arriving. `newMessageMinute`
  /// moves with the server's own event stream (`ServerMetrics`), so today's bar grows while
  /// the page is open without anything here keeping time, and it moves at most once a
  /// minute, so a busy server costs one read a minute rather than one a sample. Never the
  /// snapshot, which moves on every sample and would re-evaluate this section with it.
  private struct ReloadKey: Hashable {
    var range: HomeDashboard.FlowRange
    var arrived: Date?
  }

  var body: some View {
    @Bindable var home = model.home
    HomeChartSection(
      "Messages", rangeLabel: "Range", range: $home.activityRange, screen: home.activity,
      placeholder: HomeActivity.sample, subject: "message activity", model: model,
      reloadKey: ReloadKey(range: home.activityRange, arrived: model.metrics.newMessageMinute)
    ) { activity in
      content(activity)
    }
  }

  @ViewBuilder
  private func content(_ activity: HomeActivity) -> some View {
    let range = model.home.activityRange
    let flow = activity.flow
    let visible = HomeDashboard.visibleDays(flow, range: range)
    let inRange = MessageFlow(days: visible, heatmap: flow.heatmap)

    EqualHeightGrid(minimumColumnWidth: 160, spacing: 12) {
      comparisonTile(
        "Today", HomeDashboard.today(flow), baseline: "last week", detail: visible.last)
      comparisonTile(
        "Last 7 days", HomeDashboard.lastSevenDays(flow), baseline: "the week before",
        detail: nil)
      StatCard(
        title: "In \(range.title.lowercased())", value: inRange.total.formatted(),
        detail: "\(inRange.sent.formatted()) sent · \(inRange.received.formatted()) received")
      StatCard(
        title: "Busiest day",
        value: HomeDashboard.busiestDay(flow, range: range)
          .map { $0.start.formatted(.dateTime.month(.abbreviated).day()) } ?? "-",
        detail: HomeDashboard.busiestDay(flow, range: range)
          .map { $0.total.counted("message") })
    }

    EqualHeightGrid(minimumColumnWidth: 380, spacing: 16) {
      // The charts are `Equatable` and `.equatable()`, so a body re-run above them (the
      // section follows the screen and the range) rebuilds a chart only when its data moved.
      HomeCard("Per day", symbol: "chart.bar") {
        HomeFlowChart(days: visible).equatable()
        serviceBreakdown(inRange.byService)
      }
      HomeCard("Busiest conversations", symbol: "bubble.left.and.bubble.right") {
        HomeBusiestChats(chats: activity.chats, contactNames: activity.contactNames)
      }
      HomeCard("When", symbol: "calendar") {
        // The heatmap covers everything that was read, which for the week range is the
        // two weeks behind the comparison: two samples of each weekday rather than one.
        HomeHeatmap(heatmap: flow.heatmap).equatable()
      }
      HomeCard("New conversations", symbol: "person.badge.plus") {
        HomeNewChats(chats: activity.newChats, contactNames: activity.contactNames, now: now)
      }
    }
  }

  private func comparisonTile(
    _ title: String, _ comparison: HomeDashboard.Comparison?, baseline: String,
    detail day: MessageFlow.Day?
  ) -> StatCard {
    let sentence = comparison?.describe(against: baseline)
    let split = day.map { "\($0.sent.formatted()) sent · \($0.received.formatted()) received" }
    return StatCard(
      title: title,
      value: comparison.map { $0.current.formatted() } ?? "-",
      detail: sentence ?? split)
  }

  @ViewBuilder
  private func serviceBreakdown(_ services: [String: Int]) -> some View {
    let sorted = services.sorted {
      $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key
    }
    if !sorted.isEmpty {
      HStack(spacing: 16) {
        ForEach(sorted, id: \.key) { service, count in
          HomeFigure(label: HomeDashboard.serviceName(service), value: count.formatted())
            .fixedSize()
        }
      }
    }
  }
}

/// Sent and received per day, stacked.
private struct HomeFlowChart: View, Equatable {
  let days: [MessageFlow.Day]

  var body: some View {
    let total = days.reduce(0) { $0 + $1.total }
    Chart {
      ForEach(days) { day in
        BarMark(
          x: .value("Day", day.start, unit: .day),
          y: .value("Messages", day.received)
        )
        .foregroundStyle(by: .value("Direction", "Received"))
        BarMark(
          x: .value("Day", day.start, unit: .day),
          y: .value("Messages", day.sent)
        )
        .foregroundStyle(by: .value("Direction", "Sent"))
      }
    }
    .chartForegroundStyleScale(["Received": Color.accentColor, "Sent": Color.green])
    .chartLegend(position: .top, alignment: .leading)
    .chartFrame(height: 180)
    .accessibilityLabel("Messages per day")
    .accessibilityValue("\(total.counted("message")) over \(days.count.counted("day"))")
  }
}

/// Messages by weekday and hour: when this account is busy.
///
/// Drawn from shapes and NOT a `Chart`. A rectangle mark on a numeric hour axis has no
/// width of its own, so a chart drew a dash where each cell belongs; a row of cells per
/// weekday fills its width at any size. `Equatable`, so it is rebuilt when the counts
/// move and not whenever the section above it is re-evaluated.
private struct HomeHeatmap: View, Equatable {
  let heatmap: [[Int]]

  var body: some View {
    let rows = HomeDashboard.heatRows(heatmap, calendar: .current)
    HStack(alignment: .top, spacing: Self.nameGap) {
      // Both columns end in one line of the same text, so a weekday's name and its cells
      // are the same height and sit on the same line.
      VStack(alignment: .leading, spacing: Self.cellSpacing) {
        ForEach(rows) { row in
          Text(row.name).frame(maxHeight: .infinity)
        }
        Text(verbatim: " ")
      }
      VStack(spacing: Self.cellSpacing) {
        ForEach(rows) { row in
          HStack(spacing: Self.cellSpacing) {
            ForEach(row.cells) { cell in
              // An empty hour keeps a faint cell, so a quiet week reads as a grid with
              // nothing in it and not as a card that failed to load.
              RoundedRectangle(cornerRadius: Self.cellCornerRadius, style: .continuous)
                .fill(
                  Color.accentColor.opacity(
                    Self.emptyOpacity + (1 - Self.emptyOpacity) * cell.intensity))
            }
          }
          .frame(maxHeight: .infinity)
        }
        // Four labels in four equal parts, so each starts under the hour it names.
        HStack(spacing: 0) {
          ForEach(HomeDashboard.hourMarks(every: Self.hoursPerLabel, calendar: .current)) { mark in
            Text(mark.date, format: .dateTime.hour())
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }
    }
    .font(.caption2)
    .foregroundStyle(.secondary)
    .chartFrame(height: 180)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Messages by weekday and hour")
    .accessibilityValue(HomeDashboard.heatSummary(rows))
  }

  private static let cellSpacing: CGFloat = 3
  private static let cellCornerRadius: CGFloat = 3
  private static let nameGap: CGFloat = 8
  /// How much of the accent an hour with nothing in it still shows.
  private static let emptyOpacity = 0.06
  private static let hoursPerLabel = 6
}

/// The five conversations with the most messages in the range.
private struct HomeBusiestChats: View {
  let chats: [ActivityReads.ChatActivity]
  let contactNames: [String: String]

  var body: some View {
    if chats.isEmpty {
      SectionEmptyText("No messages in this range.")
    } else {
      let most = chats.map(\.count).max() ?? 1
      VStack(alignment: .leading, spacing: 10) {
        ForEach(chats, id: \.chatRowID) { chat in
          let label = ConversationLabel(
            for: ChatInterface.ChatSummary(
              guid: chat.guid, displayName: chat.displayName, participants: chat.participants),
            contactNames: contactNames)
          VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
              chatSymbol(isGroup: chat.isGroup)
              Text(label.name).lineLimit(1).truncationMode(.tail)
              Spacer(minLength: 8)
              Text(chat.count.formatted()).monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.callout)
            ProgressView(value: Double(chat.count), total: Double(max(most, 1)))
              .progressViewStyle(.linear)
              .accessibilityHidden(true)
          }
          .accessibilityElement(children: .combine)
          .accessibilityLabel(label.name)
          .accessibilityValue(chat.count.counted("message"))
        }
      }
    }
  }
}

/// The conversations that began in the range, newest first: who this account started
/// talking to, and how much has been said since.
private struct HomeNewChats: View {
  let chats: [ActivityReads.NewChat]
  let contactNames: [String: String]
  let now: Date

  var body: some View {
    if chats.isEmpty {
      SectionEmptyText("No new conversations in this range.")
    } else {
      VStack(alignment: .leading, spacing: 10) {
        ForEach(chats, id: \.chatRowID) { chat in
          let label = ConversationLabel(
            for: ChatInterface.ChatSummary(
              guid: chat.guid, displayName: chat.displayName, participants: chat.participants),
            contactNames: contactNames)
          let started = HomeDashboard.relative(chat.started, to: now)
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            chatSymbol(isGroup: chat.isGroup)
            VStack(alignment: .leading, spacing: 2) {
              Text(label.name).lineLimit(1).truncationMode(.tail)
              Text("Started \(started)")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(chat.count.formatted()).monospacedDigit().foregroundStyle(.secondary)
          }
          .font(.callout)
          .accessibilityElement(children: .combine)
          .accessibilityLabel(label.name)
          .accessibilityValue("started \(started), \(chat.count.counted("message"))")
        }
      }
    }
  }
}

/// The group-or-direct mark in front of a conversation's name.
///
/// In a fixed frame: `person.3.fill` is wider than `person.fill`, and without one the names
/// in a list start at two different x positions depending on which kind of chat each row is.
@ViewBuilder
private func chatSymbol(isGroup: Bool) -> some View {
  Image(systemName: isGroup ? "person.3.fill" : "person.fill")
    .foregroundStyle(.secondary)
    .frame(width: SettingsMetrics.iconColumnWidth)
    .accessibilityHidden(true)
}
