//  HomeDashboard
//  What Home says about the server, decided off the view.
//
//  Home is a dashboard: every card is a summary of state some other page owns in full. The
//  summarizing is where it can be wrong: a service counted as a problem when it is only
//  switched off, a failure bucketed into the wrong hour, the next scheduled send read off a
//  canceled row. So every one of those rules is here, as a pure function, where a test can
//  pose it a question. Touching a SwiftUI `View` type from a test process traps; see
//  `Sources/BlueBubblesApp/AGENTS.md`, "Policy lives off the view".
//
//  Anything that reads the clock takes `now` as a parameter, for the same reason
//  `BlockedClientSummary` does.

import BBAppStore
import BBEvents
import BBHostInfo
import BBIMessage
import BBInterfaces
import BBServiceKit
import Foundation

package enum HomeDashboard {

  /// What `GET /server/info` reports as `computer_id`, which a client shows to say which Mac
  /// it is connected to. Read once: a host renamed while the app runs is a rare case, and
  /// the app's next launch shows it.
  package static let computerIdentifier = SystemInfo.computerIdentifier()

  // MARK: - Services

  /// Every registered service, reduced to what Home can say in one tile and one list.
  package struct ServiceRollup: Equatable {

    /// A service that is meant to be running and is not.
    package struct Problem: Equatable, Identifiable {
      /// The registry key, for identity only; never shown.
      package let id: String
      package let name: String
      package let line: ServiceStatusSummary.Line
      package let tone: StatusTone
    }

    package var running = 0
    /// Coming up, or running and measurably working towards fully functional: a search
    /// index being built. Neither is complete and neither needs anything from the person.
    package var starting = 0
    /// Meant to run and not running yet (`ServiceHealth.waiting`), by what it waits on.
    package var queued = 0
    package var awaitingPermission = 0
    package var awaitingPerson = 0
    /// Deliberately not running: switched off, behind a switched-off dependency, or nothing
    /// to do. Counted so the population adds up, and never shown: every install has most
    /// connection methods off, and a number nobody can act on is noise on a dashboard.
    package var off = 0
    /// Worst first, then by name, so the list does not reshuffle while nothing changes.
    package var problems: [Problem] = []

    package var waiting: Int { queued + awaitingPermission + awaitingPerson }

    package var tone: StatusTone {
      if problems.contains(where: { $0.tone == .problem }) { return .problem }
      if !problems.isEmpty { return .attention }
      if running == 0 && starting == 0 { return .informational }
      return .good
    }

    /// One line for the tile.
    ///
    /// Kept short regardless of how many services need attention: `detail` already names the
    /// service (for one) or the count (for several), and repeating the count here truncates
    /// the headline in a narrow dashboard tile.
    package var headline: String {
      if !problems.isEmpty { return "Needs attention" }
      return "\(running) running"
    }

    /// The second line of the tile: WHICH service, when it is one, so nobody has to go and
    /// find out; a count otherwise, since a tile cannot list four. With no problems, what is
    /// still coming, because that is the other half of the question "is it all up?".
    package var detail: String? {
      switch problems.count {
      case 0: pendingSummary
      case 1: problems[0].name
      default: "\(problems.count.counted("service"))"
      }
    }

    /// "2 starting · 3 waiting", or nil when nothing is still to come.
    package var pendingSummary: String? {
      var parts: [String] = []
      if starting > 0 { parts.append("\(starting) starting") }
      if waiting > 0 { parts.append("\(waiting) waiting") }
      return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The card's footer: everything meant to run, in one line, kept apart from the list of
    /// problems above it so a count cannot read as belonging to the last service listed.
    /// What waits on somebody is named, because it will not resolve on its own.
    ///
    /// Nil on a settled server with no problems: the card's own line already says
    /// "N running", and a footer saying it again under it reads as a mistake.
    package var footer: String? {
      if problems.isEmpty && starting == 0 && waiting == 0 { return nil }
      var parts = ["\(running) running"]
      if starting > 0 { parts.append("\(starting) starting") }
      if queued > 0 { parts.append("\(queued) waiting to start") }
      if awaitingPermission > 0 { parts.append("\(awaitingPermission) waiting for a permission") }
      if awaitingPerson > 0 { parts.append("\(awaitingPerson) waiting for you") }
      return parts.joined(separator: " · ")
    }

    /// How much of what is meant to run is up, 0...1, or nil when there is nothing left to
    /// come and no bar is worth drawing.
    ///
    /// Everything except `off` is meant to run, a failed service included: a bar that read
    /// full beside a failure would be the dashboard contradicting itself. Running-but-degraded
    /// counts as up, since it is. Nil once nothing is starting or waiting, so a healthy server
    /// draws no bar at all, and a bar on the card means something is still to happen.
    package var progress: Double? {
      guard starting + waiting > 0 else { return nil }
      let degraded = problems.filter { $0.tone == .attention }.count
      let up = running + degraded
      let meant = running + starting + waiting + problems.count
      return meant == 0 ? nil : Double(up) / Double(meant)
    }
  }

  /// - Parameter name: a service's display name, from its manifest. A closure rather than the
  ///   catalog, so a test can name services without registering any.
  package static func rollup(
    _ healths: [ServiceIdentifier: ServiceHealth],
    name: (ServiceIdentifier) -> String
  ) -> ServiceRollup {
    var rollup = ServiceRollup()
    for (id, health) in healths {
      // Which group a state is in is `ServiceHealth.classification`'s, so this card and the
      // Integrations page cannot disagree about it; only the counting is Home's.
      switch health.classification {
      case .working: rollup.running += 1
      case .underway:
        // A `degraded` with a fraction is here too: the sidebar already lists it as a task
        // with a bar, and its reason carries a count that moves every report, so listed as
        // a problem its text would change on Home for the length of the build.
        if case .waiting(_, .queued) = health { rollup.queued += 1 } else { rollup.starting += 1 }
      case .off: rollup.off += 1
      case .needsPerson:
        if case .waiting(_, .permission) = health {
          rollup.awaitingPermission += 1
        } else {
          rollup.awaitingPerson += 1
        }
      case .impaired, .down:
        // `ServiceStatusSummary` is the sentence the Integrations page shows for the same
        // state; Home saying something different about the same service would be two pages
        // disagreeing. The tone is Home's own ordering: down before impaired.
        guard let line = ServiceStatusSummary.line(for: health) else { continue }
        let tone: StatusTone = health.classification == .down ? .problem : .attention
        rollup.problems.append(
          ServiceRollup.Problem(id: id.rawValue, name: name(id), line: line, tone: tone))
      }
    }
    rollup.problems.sort { lhs, rhs in
      if lhs.tone != rhs.tone { return lhs.tone == .problem }
      return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }
    return rollup
  }

  // MARK: - Tiles

  /// A tile's value and how it reads.
  package struct Tile: Equatable {
    package let value: String
    package var detail: String?
    package let tone: StatusTone

    package init(value: String, detail: String? = nil, tone: StatusTone) {
      self.value = value
      self.detail = detail
      self.tone = tone
    }
  }

  /// The Private API tile. Three states, not two, for the reason `PrivateAPIPresence` gives:
  /// switched off and switched-on-but-broken ask opposite things of the person.
  ///
  /// The detail names which helpers are up, because there is one per app and they come and
  /// go separately: FaceTime down while every Messages route works is a real state.
  package static func privateAPITile(
    _ presence: PrivateAPIPresence, connected: ConnectedHelpers = []
  ) -> Tile {
    let helpers: String? =
      switch (connected.contains(.messages), connected.contains(.faceTime)) {
      case (true, true): "Messages and FaceTime"
      case (true, false): "Messages only"
      case (false, true): "FaceTime only"
      case (false, false): nil
      }
    return switch presence {
    case .connected: Tile(value: "Connected", detail: helpers, tone: .good)
    case .enabledButNotWorking: Tile(value: "Not connected", tone: .problem)
    case .notEnabled: Tile(value: "Off", tone: .informational)
    }
  }

  /// "3 d 4 h", "12 min": two units at most, because a dashboard tile is read at a glance.
  package static func uptime(_ seconds: TimeInterval) -> String {
    guard seconds >= 60 else { return "Just started" }
    return Duration.seconds(Int(seconds)).formatted(
      .units(allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 2))
  }

  /// "Up 3h 5m", or "Just started" for the first minute, where a duration has nothing to
  /// say yet.
  package static func upFor(_ seconds: TimeInterval) -> String {
    seconds >= 60 ? "Up \(uptime(seconds))" : uptime(seconds)
  }

  // MARK: - Header

  /// The two lines at the top of Home: what the server is doing, and the one thing worth
  /// saying about that.
  package struct Headline: Equatable {
    package let title: String
    package let detail: String?
    /// Work is in flight, so a spinner stands where the state's symbol would.
    package let isWorking: Bool
  }

  /// While the server comes up the headline is the STEP it is on, not "Starting…": on a
  /// Mac with years of messages a start is minutes, and a word that never moves reads as
  /// hung. Running, it is how long for. Stopped or failed it is the state alone: what to do
  /// about either is the notice or the attention row under the header.
  package static func headline(
    phase: ServerPhase, stage: StartupStage?, uptime: TimeInterval?
  ) -> Headline {
    if let stage {
      return Headline(title: stage.label, detail: stage.detail, isWorking: true)
    }
    return Headline(
      title: phase.label,
      detail: phase.isRunning ? uptime.map(upFor) : nil,
      isWorking: phase.isBusy)
  }

  // MARK: - Attention

  /// Something the person has to act on, in the order Home stacks them.
  package enum AttentionItem: Equatable, Identifiable {
    /// The server did not come up. First, because nothing else on the page is true.
    case startupFailed(reason: String)
    /// A required permission is missing, which is a start gate for whatever needs it.
    case permissionsMissing(count: Int)
    /// Unread alerts, and the title of the newest one, which is usually the one that matters.
    case unreadAlerts(count: Int, latest: String?)
    /// A release Sparkle found and chose not to interrupt with.
    case updateAvailable(version: String)

    package var id: String {
      switch self {
      case .startupFailed: "startup"
      case .permissionsMissing: "permissions"
      case .unreadAlerts: "alerts"
      case .updateAvailable: "update"
      }
    }
  }

  package static func attention(
    startupFailure: String?,
    missingPermissions: Int,
    unreadAlerts: Int,
    latestUnreadAlert: String?,
    availableVersion: String?
  ) -> [AttentionItem] {
    var items: [AttentionItem] = []
    if let startupFailure { items.append(.startupFailed(reason: startupFailure)) }
    if missingPermissions > 0 { items.append(.permissionsMissing(count: missingPermissions)) }
    if unreadAlerts > 0 {
      items.append(.unreadAlerts(count: unreadAlerts, latest: latestUnreadAlert))
    }
    if let availableVersion { items.append(.updateAvailable(version: availableVersion)) }
    return items
  }

  // MARK: - Time buckets

  /// `date` with its seconds dropped: the `now` a view is handed.
  ///
  /// A view's inputs decide whether SwiftUI re-evaluates it, and `.now` read inside a body
  /// is a different input every time, so nothing under it can ever be skipped. Every clock
  /// reading Home passes into a card goes through this, so a card that draws a window
  /// ending "now" is re-evaluated once a minute rather than on every sample, and the window
  /// it draws is the same to the minute either way.
  package static func minute(_ date: Date) -> Date {
    Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded(.down) * 60)
  }

  /// "now", "3 minutes ago", "in 2 hours": `date` relative to `now`, to the minute.
  ///
  /// Not `formatted(.relative(…))`, which measures from the real clock and says "5 seconds
  /// ago", then "10 seconds ago": a string that changes on every sample for the first
  /// minute after anything happens, and in the toolbar, which is glass, a changed string
  /// is a glass re-sample.
  /// Both ends are dropped to the minute, so the result moves once a minute and never
  /// mentions seconds.
  ///
  /// The app's one relative age, on Home and off it (the audit log, scheduled messages,
  /// webhook deliveries, registered devices), so a phrase reads the same on every page.
  /// `SharedComponentPolicyTests` refuses a relative formatter anywhere else.
  package static func relative(_ date: Date, to now: Date) -> String {
    let formatter = RelativeDateTimeFormatter()
    formatter.dateTimeStyle = .named
    formatter.unitsStyle = .full
    return formatter.localizedString(for: minute(date), relativeTo: minute(now))
  }

  /// A count in one bucket of time, for a bar chart.
  package struct Bucket: Equatable, Identifiable {
    package let start: Date
    package let count: Int
    package var id: Date { start }
  }

  /// Counts `dates` into the `hours` hourly buckets ending with the current hour.
  ///
  /// Every hour is present, including the empty ones, because a chart drawn only from the
  /// hours that had something in them puts a quiet night and a busy minute side by side.
  /// A date outside the window is dropped rather than clamped into the first or last bar.
  package static func hourly(
    _ dates: [Date], now: Date, hours: Int = 24, calendar: Calendar = .current
  ) -> [Bucket] {
    guard hours > 0,
      let currentHour = calendar.dateInterval(of: .hour, for: now)?.start
    else { return [] }
    let starts = (0..<hours).reversed().compactMap {
      calendar.date(byAdding: .hour, value: -$0, to: currentHour)
    }
    guard let first = starts.first else { return [] }
    var counts = [Date: Int]()
    for date in dates where date >= first && date <= now {
      guard let hour = calendar.dateInterval(of: .hour, for: date)?.start else { continue }
      counts[hour, default: 0] += 1
    }
    return starts.map { Bucket(start: $0, count: counts[$0] ?? 0) }
  }

  /// One bar of a row of bars: which bucket it is, and how tall it stands against the
  /// tallest, from 0 (nothing in it) to 1.
  package struct Bar: Equatable, Identifiable {
    package let id: Date
    package let fraction: Double
  }

  /// `buckets` as bars scaled to the tallest of them. All empty is all zero, never a
  /// division by nothing.
  package static func bars(_ buckets: [Bucket]) -> [Bar] {
    let tallest = buckets.map(\.count).max() ?? 0
    return buckets.map { bucket in
      Bar(id: bucket.start, fraction: tallest > 0 ? Double(bucket.count) / Double(tallest) : 0)
    }
  }

  /// Every `interval`th bucket from the first, for the labels under a row of bars.
  package static func marks(_ buckets: [Bucket], every interval: Int) -> [Bucket] {
    guard interval > 0 else { return [] }
    return stride(from: 0, to: buckets.count, by: interval).map { buckets[$0] }
  }

  // MARK: - Message flow

  /// How far back the message-flow card looks.
  package enum FlowRange: CaseIterable, Identifiable, Hashable {
    case week, month, quarter, year

    package var id: Self { self }

    package var days: Int {
      switch self {
      case .week: 7
      case .month: 30
      case .quarter: 90
      case .year: 365
      }
    }

    package var title: String {
      switch self {
      case .week: "7 days"
      case .month: "30 days"
      case .quarter: "90 days"
      case .year: "1 year"
      }
    }

    /// Days to READ, which is more than the days to draw for the shortest range: the "last
    /// 7 days" figure compares against the 7 before, so a week's chart still needs
    /// two weeks of rows.
    package var daysToRead: Int { max(days, 14) }
  }

  /// A figure and the one it is compared against.
  package struct Comparison: Equatable {
    package let current: Int
    package let previous: Int

    /// Nil when there is nothing to compare against: "up infinity percent" on a quiet week
    /// is not a sentence anyone can use.
    package var percentChange: Int? {
      guard previous > 0 else { return nil }
      return Int(((Double(current - previous) / Double(previous)) * 100).rounded())
    }

    /// "12% more than", "3% fewer than", "Same as", or nil when there is no baseline.
    package func describe(against baseline: String) -> String? {
      guard let change = percentChange else { return nil }
      if change == 0 { return "Same as \(baseline)" }
      return change > 0
        ? "\(change)% more than \(baseline)"
        : "\(-change)% fewer than \(baseline)"
    }
  }

  /// Today against the same weekday a week earlier, which is the comparison that means
  /// something: Monday against Sunday is mostly a statement about weekends.
  package static func today(_ flow: MessageFlow) -> Comparison? {
    guard let today = flow.days.last else { return nil }
    let weekAgo = flow.days.count >= 8 ? flow.days[flow.days.count - 8].total : 0
    return Comparison(current: today.total, previous: weekAgo)
  }

  /// The last seven days, today included, against the seven before them.
  package static func lastSevenDays(_ flow: MessageFlow) -> Comparison {
    let recent = flow.days.suffix(7).reduce(0) { $0 + $1.total }
    let before = flow.days.dropLast(7).suffix(7).reduce(0) { $0 + $1.total }
    return Comparison(current: recent, previous: before)
  }

  /// The days the chart draws: the range, not everything that was read for the comparison.
  package static func visibleDays(_ flow: MessageFlow, range: FlowRange) -> [MessageFlow.Day] {
    Array(flow.days.suffix(range.days))
  }

  /// The busiest day in the range, or nil when nothing was sent or received at all.
  package static func busiestDay(_ flow: MessageFlow, range: FlowRange) -> MessageFlow.Day? {
    let days = visibleDays(flow, range: range)
    guard let busiest = days.max(by: { $0.total < $1.total }), busiest.total > 0 else {
      return nil
    }
    return busiest
  }

  /// A service name as a person reads it. `message.service` is Apple's string, and a row
  /// with none is keyed by the empty string.
  /// One hour of one weekday in the grid of when messages arrive: how busy it is against
  /// the busiest hour of the week, from 0 (nothing in it) to 1.
  package struct HeatCell: Equatable, Identifiable {
    /// The hour of the day, 0 to 23.
    package let id: Int
    package let count: Int
    package let intensity: Double
  }

  /// One weekday of that grid.
  package struct HeatRow: Equatable, Identifiable {
    /// The weekday, 0 for Sunday, whichever day the week starts on.
    package let id: Int
    package let name: String
    package let cells: [HeatCell]
  }

  /// `heatmap` (a weekday, Sunday first, then an hour) as seven rows of twenty-four cells,
  /// starting on the day the calendar's week starts on, so the grid reads the way a
  /// calendar on this Mac does. A short or missing row is empty hours, never a trap, and a
  /// week with nothing in it is all zero, never a division by nothing.
  package static func heatRows(_ heatmap: [[Int]], calendar: Calendar) -> [HeatRow] {
    let busiest = heatmap.flatMap { $0 }.max() ?? 0
    let names = calendar.shortWeekdaySymbols
    return (0..<7).map { offset in
      let weekday = (calendar.firstWeekday - 1 + offset) % 7
      let counts = heatmap.indices.contains(weekday) ? heatmap[weekday] : []
      return HeatRow(
        id: weekday, name: names.indices.contains(weekday) ? names[weekday] : "",
        cells: (0..<24).map { hour in
          let count = counts.indices.contains(hour) ? counts[hour] : 0
          return HeatCell(
            id: hour, count: count,
            intensity: busiest > 0 ? Double(count) / Double(busiest) : 0)
        })
    }
  }

  /// The grid in words, for a reader who cannot see its shading: the first of the busiest
  /// hours, or that there is nothing.
  package static func heatSummary(_ rows: [HeatRow]) -> String {
    for row in rows {
      if let cell = row.cells.first(where: { $0.count > 0 && $0.intensity >= 1 }) {
        return "Busiest: \(row.name) at \(cell.id):00"
      }
    }
    return "No messages"
  }

  /// An hour of the day to label, and a date that falls in it.
  package struct HourMark: Equatable, Identifiable {
    /// The hour of the day, 0 to 23.
    package let id: Int
    package let date: Date
  }

  /// Every `interval`th hour of a day from midnight, for the labels under the grid. The
  /// dates are on a fixed day, never today: a label names an hour, and a body that reads
  /// the clock is redrawn by it.
  package static func hourMarks(every interval: Int, calendar: Calendar) -> [HourMark] {
    guard interval > 0 else { return [] }
    let day = calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 0))
    return stride(from: 0, to: 24, by: interval).compactMap { hour in
      calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day)
        .map { HourMark(id: hour, date: $0) }
    }
  }

  package static func serviceName(_ service: String) -> String {
    service.isEmpty ? "Other" : service
  }

  // MARK: - Server history

  /// How far back the server card looks. The hour is the server's in-memory ring and needs
  /// no read; the rest come from `metric_minute`.
  package enum HistoryRange: CaseIterable, Identifiable, Hashable {
    case hour, day, week, month

    package var id: Self { self }

    package var title: String {
      switch self {
      case .hour: "1 hour"
      case .day: "24 hours"
      case .week: "7 days"
      case .month: "30 days"
      }
    }

    package var duration: TimeInterval {
      switch self {
      case .hour: 3_600
      case .day: 86_400
      case .week: 7 * 86_400
      case .month: 30 * 86_400
      }
    }

    /// The width of one point on the chart. Chosen so every range draws 60 to 180 points:
    /// thirty days of minutes is 43,200 marks, which is a slow chart of solid color.
    package var bucket: TimeInterval {
      switch self {
      case .hour: 60
      case .day: 600
      case .week: 3_600
      case .month: 4 * 3_600
      }
    }
  }

  /// How a metric's minutes combine into a wider bucket.
  package enum Rollup: Equatable {
    /// A count of things that happened: requests, events, pushes.
    case sum
    /// A level: the most clients connected at once.
    case maximum
    /// A reading: memory, CPU, latency.
    case mean
  }

  package static func rollup(for metric: MetricKey) -> Rollup {
    switch metric {
    case .requests, .requestErrors, .events, .newMessages, .pushDelivered, .pushFailed: .sum
    case .socketClients: .maximum
    case .averageLatencyMilliseconds, .memoryMegabytes, .cpuPercent: .mean
    }
  }

  /// Folds minutes into buckets of `width` seconds, aligned to the epoch so a bucket's
  /// boundaries do not move between reads. A bucket with no minutes in it is absent, not
  /// zero: the server was not running, and the chart should show a gap.
  package static func downsample(
    _ points: [MetricPoint], bucket width: TimeInterval, rule: Rollup
  ) -> [MetricPoint] {
    guard width > 60 else { return points }
    var groups: [Date: [Double]] = [:]
    for point in points {
      let start = Date(
        timeIntervalSince1970: (point.minute.timeIntervalSince1970 / width).rounded(.down)
          * width)
      groups[start, default: []].append(point.value)
    }
    return groups.keys.sorted().map { start in
      let values = groups[start] ?? []
      let value: Double =
        switch rule {
        case .sum: values.reduce(0, +)
        case .maximum: values.max() ?? 0
        case .mean: values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
        }
      return MetricPoint(minute: start, value: value)
    }
  }

  /// The share of `[start, now]` a subject was up, from its spans. Overlapping spans (a
  /// crash-closed span meeting the next run's) are not double-counted.
  package static func availability(
    _ spans: [AvailabilitySpan], subject: AvailabilitySubject, from start: Date, to now: Date
  ) -> Double? {
    let window = now.timeIntervalSince(start)
    guard window > 0 else { return nil }
    let clipped = spans.filter { $0.subject == subject }
      .map { (span: AvailabilitySpan) -> (Date, Date) in
        (max(span.start, start), min(span.end ?? now, now))
      }
    let intervals = clipped.filter { $0.0 < $0.1 }.sorted { $0.0 < $1.0 }
    var covered: TimeInterval = 0
    var reach = start
    for (from, to) in intervals where to > reach {
      covered += to.timeIntervalSince(max(from, reach))
      reach = to
    }
    return min(1, covered / window)
  }

  // MARK: - Library

  /// Attachment totals, in the buckets `CountReads.mediaBucket` files them under.
  package struct MediaBreakdown: Equatable {
    package var images = 0
    package var videos = 0
    package var audio = 0
    package var locations = 0
    package var other = 0

    package init(
      images: Int = 0, videos: Int = 0, audio: Int = 0, locations: Int = 0, other: Int = 0
    ) {
      self.images = images
      self.videos = videos
      self.audio = audio
      self.locations = locations
      self.other = other
    }

    /// From the repository's keys. A key this does not know lands in `other` rather than
    /// vanishing, so the five always add up to the attachment total.
    package init(counts: [String: Int]) {
      for (kind, count) in counts {
        switch kind {
        case "image": images += count
        case "video": videos += count
        case "audio": audio += count
        case "location": locations += count
        default: other += count
        }
      }
    }
  }

  // MARK: - Scheduled messages

  package struct ScheduleSummary: Equatable {
    package var pending = 0
    package var failed = 0
    /// The soonest pending send, or nil when nothing is pending.
    package var nextDue: Date?

    package init(pending: Int = 0, failed: Int = 0, nextDue: Date? = nil) {
      self.pending = pending
      self.failed = failed
      self.nextDue = nextDue
    }
  }

  /// Read through the declared status enum, never a string comparison: a renamed case is a
  /// compile error here rather than a tile that quietly counts nothing.
  package static func schedule(_ rows: [(status: String, scheduledFor: Date)]) -> ScheduleSummary {
    var summary = ScheduleSummary()
    for row in rows {
      switch ScheduledMessageStatus(rawValue: row.status) {
      case .pending:
        summary.pending += 1
        summary.nextDue = min(summary.nextDue ?? row.scheduledFor, row.scheduledFor)
      case .failed:
        summary.failed += 1
      case .sent, .canceled, .none:
        break
      }
    }
    return summary
  }

  // MARK: - Delivery

  package struct PushSummary: Equatable {
    package var devices = 0
    /// The device heard from most recently. A device that has never reported activity is
    /// never this one.
    package var mostRecent: Recent?

    package init(devices: Int = 0, mostRecent: Recent? = nil) {
      self.devices = devices
      self.mostRecent = mostRecent
    }

    package struct Recent: Equatable {
      package let name: String
      package let at: Date

      package init(name: String, at: Date) {
        self.name = name
        self.at = at
      }
    }
  }

  package static func push(_ devices: [(name: String, lastActive: Date?)]) -> PushSummary {
    var summary = PushSummary(devices: devices.count)
    for device in devices {
      guard let at = device.lastActive else { continue }
      if summary.mostRecent.map({ at > $0.at }) ?? true {
        summary.mostRecent = PushSummary.Recent(name: device.name, at: at)
      }
    }
    return summary
  }

  package struct WebhookSummary: Equatable {
    package var registered = 0
    /// Endpoints whose LAST delivery failed. A webhook that failed once and has delivered
    /// since is not failing.
    package var failing = 0

    package var tone: StatusTone {
      if registered == 0 { return .informational }
      return failing > 0 ? .attention : .good
    }
  }

  /// - Parameters:
  ///   - registered: how many webhooks the table holds, or nil when that read did not land.
  ///   - deliveries: the tracker's last outcome per webhook id.
  package static func webhooks(
    registered: Int?, deliveries: [Int64: WebhookDeliveryState]
  ) -> WebhookSummary {
    let failing = deliveries.values.filter { $0.outcome.isFailure }.count
    // The tracker can outlive a deleted row, so the table's count, when there is one, is
    // the ceiling on how many can be failing.
    let total = registered ?? deliveries.count
    return WebhookSummary(registered: total, failing: min(failing, total))
  }
}

/// Which of the two injected helpers, one per app, are connected.
package struct ConnectedHelpers: OptionSet, Sendable {
  package let rawValue: Int
  package init(rawValue: Int) { self.rawValue = rawValue }

  package static let messages = ConnectedHelpers(rawValue: 1 << 0)
  package static let faceTime = ConnectedHelpers(rawValue: 1 << 1)
}
