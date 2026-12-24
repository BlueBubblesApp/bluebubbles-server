//  HomeDashboardTests
//  What Home says about the server, and the summaries it could get wrong.

import BBAppStore
import BBEvents
import BBInterfaces
import BBServiceKit
import Foundation
import Testing

@testable import BlueBubblesApp
@testable import BlueBubblesAppCore

@Suite("Home dashboard")
struct HomeDashboardTests {

  private static var utc: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
  }

  // MARK: - Services

  @Test("A switched-off service is counted, not reported as a problem")
  func offIsNotAProblem() {
    // Every install that does not use ngrok has ngrok switched off. Counting that as a
    // problem would put a warning on Home that nobody can clear.
    let rollup = HomeDashboard.rollup(
      [
        ServiceIdentifier("a"): .running,
        ServiceIdentifier("b"): .inactive(reason: .switchedOff),
      ],
      name: { $0.rawValue })
    #expect(rollup.running == 1)
    #expect(rollup.off == 1)
    #expect(rollup.problems.isEmpty)
    #expect(rollup.tone == .good)
    #expect(rollup.headline == "1 running")
    #expect(rollup.detail == nil)
    // Counted so the population adds up, never shown: nobody acts on "switched off". No
    // footer on a settled server: the headline already says "1 running".
    #expect(rollup.footer == nil)
    #expect(rollup.progress == nil)
  }

  @Test("What is still to come is counted by what it waits on, and named in the footer")
  func waitingIsCountedByCause() {
    let rollup = HomeDashboard.rollup(
      [
        ServiceIdentifier("http"): .running,
        ServiceIdentifier("socket"): .running,
        ServiceIdentifier("search"): .starting,
        ServiceIdentifier("push"): .waiting(reason: .notStarted, on: .queued),
        ServiceIdentifier("contacts"): .waiting(reason: "needs Contacts", on: .permission),
        ServiceIdentifier("tailscale"): .waiting(reason: "signing in", on: .person),
        ServiceIdentifier("ngrok"): .inactive(reason: .disabledByConfiguration),
      ],
      name: { $0.rawValue })
    #expect(rollup.running == 2)
    #expect(rollup.starting == 1)
    #expect(rollup.waiting == 3)
    #expect(rollup.off == 1)
    #expect(rollup.headline == "2 running")
    #expect(rollup.detail == "1 starting · 3 waiting")
    #expect(
      rollup.footer
        == "2 running · 1 starting · 1 waiting to start · 1 waiting for a permission · "
        + "1 waiting for you")
    // Everything but the switched-off one is meant to run: two of six are up.
    #expect(rollup.progress == 2.0 / 6.0)
  }

  @Test("A settled server draws no bar, and a failure keeps the bar short of full")
  func progressMeansSomethingIsToCome() {
    let settled = HomeDashboard.rollup(
      [ServiceIdentifier("http"): .running, ServiceIdentifier("ngrok"): .inactive(reason: "off")],
      name: { $0.rawValue })
    #expect(settled.progress == nil)

    let stuck = HomeDashboard.rollup(
      [
        ServiceIdentifier("http"): .running,
        ServiceIdentifier("tunnel"): .failed(reason: "exited"),
        ServiceIdentifier("push"): .waiting(reason: .notStarted, on: .queued),
      ],
      name: { $0.rawValue })
    // One of three: the failed tunnel is meant to run and is not up.
    #expect(stuck.progress == 1.0 / 3.0)
  }

  @Test("Failed services list ahead of degraded ones, and the level is the worst")
  func problemsAreOrderedWorstFirst() {
    let rollup = HomeDashboard.rollup(
      [
        ServiceIdentifier("socket"): .degraded(reason: "the certificate expires soon"),
        ServiceIdentifier("tunnel"): .failed(reason: "exited"),
        ServiceIdentifier("http"): .running,
      ],
      name: { $0.rawValue.capitalized })
    #expect(rollup.problems.map(\.name) == ["Tunnel", "Socket"])
    #expect(rollup.tone == .problem)
    #expect(rollup.headline == "2 services need attention")
    #expect(rollup.detail == "2 services")
    #expect(rollup.footer == "1 running")
    // The same sentence the Integrations page shows for the same state.
    #expect(rollup.problems.last?.line.text == "Running, but the certificate expires soon.")
  }

  @Test("No services at all reads as unknown, not as healthy")
  func emptyIsUnknown() {
    #expect(HomeDashboard.rollup([:], name: { $0.rawValue }).tone == .informational)
  }

  // MARK: - Attention

  @Test("The services footer is drawn only when it says more than the headline")
  func servicesFooter() {
    let settled = HomeDashboard.rollup(
      [ServiceIdentifier("a"): .running, ServiceIdentifier("b"): .running],
      name: { $0.rawValue })
    // Headline and footer are both "2 running": said once.
    #expect(settled.footer == nil)

    let coming = HomeDashboard.rollup(
      [ServiceIdentifier("a"): .running, ServiceIdentifier("b"): .starting],
      name: { $0.rawValue })
    #expect(coming.footer == "1 running · 1 starting")

    let failed = HomeDashboard.rollup(
      [ServiceIdentifier("a"): .running, ServiceIdentifier("b"): .failed(reason: "no")],
      name: { $0.rawValue })
    #expect(failed.footer == "1 running")
  }

  // MARK: - Header

  @Test("While the server starts the headline is the step it is on, with a spinner")
  func headlineNamesTheStep() {
    let stage = StartupStage.assembling
    let headline = HomeDashboard.headline(phase: .starting, stage: stage, uptime: nil)
    #expect(headline.title == stage.label)
    #expect(headline.detail == stage.detail)
    #expect(headline.isWorking)
  }

  @Test("Running, the headline says how long for; stopped or failed, the state alone")
  func headlineWhenSettled() {
    let running = HomeDashboard.headline(phase: .running, stage: nil, uptime: 3 * 3_600 + 300)
    #expect(running.title == ServerPhase.running.label)
    #expect(running.detail == HomeDashboard.upFor(3 * 3_600 + 300))
    #expect(!running.isWorking)
    // No metrics sample yet: the state, and no invented duration.
    #expect(HomeDashboard.headline(phase: .running, stage: nil, uptime: nil).detail == nil)

    // An uptime left over from the run that just ended is not shown beside "Stopped".
    let stopped = HomeDashboard.headline(phase: .idle, stage: nil, uptime: 500)
    #expect(stopped.title == ServerPhase.idle.label)
    #expect(stopped.detail == nil)
    #expect(!stopped.isWorking)

    let failed = HomeDashboard.headline(phase: .failed("no"), stage: nil, uptime: nil)
    #expect(failed.title == ServerPhase.failed("no").label)
    #expect(failed.detail == nil)

    // Stopping has no stage to name and is still work in flight.
    #expect(HomeDashboard.headline(phase: .stopping, stage: nil, uptime: nil).isWorking)
  }

  @Test("An uptime under a minute is not written as a duration")
  func upForText() {
    #expect(HomeDashboard.upFor(30) == HomeDashboard.uptime(30))
    #expect(HomeDashboard.upFor(3_600) == "Up \(HomeDashboard.uptime(3_600))")
  }

  @Test("A startup failure leads, and nothing is listed that does not need acting on")
  func attentionOrder() {
    let items = HomeDashboard.attention(
      startupFailure: "port in use",
      missingPermissions: 2,
      unreadAlerts: 3,
      latestUnreadAlert: "Tunnel failed",
      availableVersion: "2.0")
    #expect(items.map(\.id) == ["startup", "permissions", "alerts", "update"])

    let quiet = HomeDashboard.attention(
      startupFailure: nil, missingPermissions: 0, unreadAlerts: 0, latestUnreadAlert: nil,
      availableVersion: nil)
    #expect(quiet.isEmpty)
  }

  // MARK: - Hourly buckets

  @Test("Every hour in the window is present, including the empty ones")
  func hourlyIncludesEmptyHours() throws {
    let now = try #require(ISO8601DateFormatter().date(from: "2026-01-02T10:30:00Z"))
    let buckets = HomeDashboard.hourly([], now: now, hours: 24, calendar: Self.utc)
    #expect(buckets.count == 24)
    #expect(buckets.allSatisfy { $0.count == 0 })
    #expect(buckets.last?.start == ISO8601DateFormatter().date(from: "2026-01-02T10:00:00Z"))
    #expect(buckets.first?.start == ISO8601DateFormatter().date(from: "2026-01-01T11:00:00Z"))
  }

  @Test("A date is counted in its own hour, and one outside the window is dropped")
  func hourlyBucketsAndDrops() throws {
    let format = ISO8601DateFormatter()
    let now = try #require(format.date(from: "2026-01-02T10:30:00Z"))
    let dates = try [
      "2026-01-02T10:05:00Z", "2026-01-02T10:29:59Z",  // this hour
      "2026-01-02T09:59:59Z",  // the hour before
      "2026-01-01T10:59:59Z",  // one second before the window opens
    ].map { try #require(format.date(from: $0)) }
    let buckets = HomeDashboard.hourly(dates, now: now, hours: 24, calendar: Self.utc)
    #expect(buckets.last?.count == 2)
    #expect(buckets.dropLast().last?.count == 1)
    #expect(buckets.reduce(0) { $0 + $1.count } == 3)
  }

  @Test("Bars stand against the tallest, and an empty day is all zero")
  func barsScaleToTheTallest() throws {
    let format = ISO8601DateFormatter()
    let now = try #require(format.date(from: "2026-01-02T10:30:00Z"))
    // Nothing at 7, two at 8, four at 9, one at 10.
    let dates = try [
      "2026-01-02T08:01:00Z", "2026-01-02T08:02:00Z",
      "2026-01-02T09:01:00Z", "2026-01-02T09:02:00Z", "2026-01-02T09:03:00Z",
      "2026-01-02T09:04:00Z",
      "2026-01-02T10:01:00Z",
    ].map { try #require(format.date(from: $0)) }
    let buckets = HomeDashboard.hourly(dates, now: now, hours: 4, calendar: Self.utc)
    #expect(HomeDashboard.bars(buckets).map(\.fraction) == [0, 0.5, 1, 0.25])
    #expect(HomeDashboard.bars(buckets).map(\.id) == buckets.map(\.start))

    let quiet = HomeDashboard.hourly([], now: now, hours: 4, calendar: Self.utc)
    #expect(HomeDashboard.bars(quiet).allSatisfy { $0.fraction == 0 })
    #expect(HomeDashboard.bars([]).isEmpty)
  }

  @Test("A day of hourly bars is labeled at every sixth, from the first")
  func marksEverySixth() throws {
    let now = try #require(ISO8601DateFormatter().date(from: "2026-01-02T10:30:00Z"))
    let buckets = HomeDashboard.hourly([], now: now, hours: 24, calendar: Self.utc)
    let marks = HomeDashboard.marks(buckets, every: 6)
    #expect(marks.map(\.start) == [buckets[0], buckets[6], buckets[12], buckets[18]].map(\.start))
    #expect(HomeDashboard.marks(buckets, every: 0).isEmpty)
  }

  @Test(
    "The weekday grid starts on the calendar's first weekday and shades against the busiest hour")
  func heatRowsFollowTheCalendar() {
    var heatmap = Array(repeating: Array(repeating: 0, count: 24), count: 7)
    heatmap[0][9] = 2  // Sunday at 9
    heatmap[1][20] = 8  // Monday at 20
    var calendar = Self.utc
    calendar.locale = Locale(identifier: "en_US")

    calendar.firstWeekday = 1
    let sundayFirst = HomeDashboard.heatRows(heatmap, calendar: calendar)
    #expect(sundayFirst.map(\.id) == [0, 1, 2, 3, 4, 5, 6])
    #expect(sundayFirst.map(\.name) == ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"])
    #expect(sundayFirst.allSatisfy { $0.cells.map(\.id) == Array(0..<24) })
    #expect(sundayFirst[0].cells[9].intensity == 0.25)
    #expect(sundayFirst[1].cells[20].intensity == 1)
    #expect(sundayFirst[1].cells[20].count == 8)
    #expect(sundayFirst[2].cells.allSatisfy { $0.intensity == 0 })

    calendar.firstWeekday = 2
    let mondayFirst = HomeDashboard.heatRows(heatmap, calendar: calendar)
    #expect(mondayFirst.map(\.id) == [1, 2, 3, 4, 5, 6, 0])
    #expect(mondayFirst.first?.name == "Mon")
    #expect(mondayFirst.last?.cells[9].intensity == 0.25)

    #expect(HomeDashboard.heatSummary(sundayFirst) == "Busiest: Mon at 20:00")
  }

  @Test("A grid with nothing in it, or with rows missing, is seven empty rows")
  func heatRowsOfNothing() {
    let calendar = Self.utc
    for heatmap in [[], [[1, 2]], Array(repeating: Array(repeating: 0, count: 24), count: 7)] {
      let rows = HomeDashboard.heatRows(heatmap, calendar: calendar)
      #expect(rows.count == 7)
      #expect(rows.allSatisfy { $0.cells.count == 24 })
    }
    let quiet = HomeDashboard.heatRows([], calendar: calendar)
    #expect(quiet.allSatisfy { row in row.cells.allSatisfy { $0.intensity == 0 } })
    #expect(HomeDashboard.heatSummary(quiet) == "No messages")
    // A short row keeps what it has and is empty after it.
    let short = HomeDashboard.heatRows([[1, 2]], calendar: calendar)
    let sunday = short.first { $0.id == 0 }
    #expect(sunday?.cells.prefix(3).map(\.intensity) == [0.5, 1, 0])
  }

  @Test("The grid is labeled at every sixth hour from midnight, on dates in those hours")
  func hourMarksEverySixth() {
    let marks = HomeDashboard.hourMarks(every: 6, calendar: Self.utc)
    #expect(marks.map(\.id) == [0, 6, 12, 18])
    #expect(marks.map { Self.utc.component(.hour, from: $0.date) } == [0, 6, 12, 18])
    #expect(HomeDashboard.hourMarks(every: 0, calendar: Self.utc).isEmpty)
  }

  // MARK: - Library

  @Test("An unknown media kind lands in other rather than vanishing")
  func mediaUnknownKind() {
    let media = HomeDashboard.MediaBreakdown(counts: [
      "image": 5, "video": 2, "location": 1, "sticker": 3, "other": 1,
    ])
    #expect(media == HomeDashboard.MediaBreakdown(images: 5, videos: 2, locations: 1, other: 4))
  }

  // MARK: - Schedule

  @Test("The next send is the soonest pending one, never a sent or canceled row")
  func scheduleNextDue() {
    let soon = Date(timeIntervalSince1970: 1_000)
    let later = Date(timeIntervalSince1970: 2_000)
    let earlier = Date(timeIntervalSince1970: 500)
    let summary = HomeDashboard.schedule([
      ("pending", later),
      ("pending", soon),
      ("sent", earlier),
      (ScheduledMessageStatus.canceled.rawValue, earlier),
      ("failed", earlier),
    ])
    #expect(summary.pending == 2)
    #expect(summary.failed == 1)
    #expect(summary.nextDue == soon)
  }

  // MARK: - Delivery

  @Test("The most recent device is the latest active one, and a silent device never is")
  func pushMostRecent() {
    let summary = HomeDashboard.push([
      ("Phone", Date(timeIntervalSince1970: 100)),
      ("Tablet", nil),
      ("Laptop", Date(timeIntervalSince1970: 300)),
    ])
    #expect(summary.devices == 3)
    #expect(summary.mostRecent?.name == "Laptop")
    #expect(HomeDashboard.push([("Tablet", nil)]).mostRecent == nil)
  }

  @Test("Only a webhook whose last delivery failed counts as failing")
  func webhookFailing() {
    let failed = WebhookDeliveryState(
      outcome: .failed("HTTP 500"), at: .now, consecutiveFailures: 2, event: "new-message",
      url: "https://example.com/a")
    let delivered = WebhookDeliveryState(
      outcome: .delivered, at: .now, consecutiveFailures: 0, event: "new-message",
      url: "https://example.com/b")
    let summary = HomeDashboard.webhooks(registered: 3, deliveries: [1: failed, 2: delivered])
    #expect(summary == HomeDashboard.WebhookSummary(registered: 3, failing: 1))
    #expect(summary.tone == .attention)
    // A tracker entry for a deleted row cannot push the failing count past the table's.
    #expect(HomeDashboard.webhooks(registered: 0, deliveries: [1: failed]).failing == 0)
  }

  // MARK: - Tiles

  @Test("Switched-off and broken Private API read differently")
  func privateAPITile() {
    #expect(HomeDashboard.privateAPITile(.notEnabled).tone == .informational)
    #expect(HomeDashboard.privateAPITile(.enabledButNotWorking).tone == .problem)
    #expect(HomeDashboard.privateAPITile(.connected).value == "Connected")
  }

  @Test("The connection tile names the method, and no server reads as a dash")
  func connectionTile() {
    #expect(HomeDashboard.connectionTile(nil).value == "-")
    // Not "Connected": Local Network connects to nothing, and the word has to fit every method.
    let lan = HomeDashboard.connectionTile(.connected(method: "Local Network"))
    #expect(lan.value == "Available")
    #expect(lan.detail == "Local Network")
    let tile = HomeDashboard.connectionTile(.reconnecting(method: "Cloudflare", detail: ""))
    #expect(tile.detail == "Cloudflare")
    #expect(tile.tone == .attention)
    // Switched off is not a fault, and the tile has to say which it is.
    let off = HomeDashboard.connectionTile(
      .unavailable(method: "Local Network", reason: "it is switched off"))
    #expect(off.detail == "Local Network: it is switched off")
  }

  // MARK: - Message flow

  private static func flow(_ totals: [Int]) -> MessageFlow {
    MessageFlow(
      days: totals.enumerated().map { index, total in
        MessageFlow.Day(start: Date(timeIntervalSince1970: Double(index) * 86_400), sent: total)
      },
      heatmap: [])
  }

  @Test("Today is compared with the same weekday a week earlier")
  func todayAgainstLastWeek() {
    // Fourteen days; today (the last) is 12 and the same weekday last week is 8.
    let flow = Self.flow([0, 0, 0, 0, 0, 0, 8, 1, 1, 1, 1, 1, 1, 12].map { $0 })
    let today = HomeDashboard.today(flow)
    #expect(today == HomeDashboard.Comparison(current: 12, previous: 8))
    #expect(today?.describe(against: "last week") == "50% more than last week")
  }

  @Test("The last seven days include today and compare with the seven before")
  func weekAgainstWeek() {
    let flow = Self.flow(Array(repeating: 2, count: 7) + Array(repeating: 1, count: 7))
    let week = HomeDashboard.lastSevenDays(flow)
    #expect(week == HomeDashboard.Comparison(current: 7, previous: 14))
    #expect(week.describe(against: "the week before") == "50% fewer than the week before")
  }

  @Test("No baseline means no sentence, not a division by zero")
  func noBaseline() {
    let comparison = HomeDashboard.Comparison(current: 5, previous: 0)
    #expect(comparison.percentChange == nil)
    #expect(comparison.describe(against: "last week") == nil)
  }

  @Test("The chart draws the range, not the extra days read for the comparison")
  func visibleDaysAreTheRange() {
    let flow = Self.flow(Array(1...14))
    #expect(HomeDashboard.FlowRange.week.daysToRead == 14)
    #expect(HomeDashboard.visibleDays(flow, range: .week).map(\.total) == Array(8...14))
    #expect(HomeDashboard.busiestDay(flow, range: .week)?.total == 14)
    #expect(HomeDashboard.busiestDay(Self.flow([0, 0]), range: .week) == nil)
  }

  // MARK: - Server history

  @Test("Counters sum, levels take the peak and readings average when minutes are folded")
  func downsampleRules() {
    let base = Date(timeIntervalSince1970: 36_000)  // on a ten-minute boundary
    let points = (0..<20).map {
      MetricPoint(minute: base.addingTimeInterval(Double($0) * 60), value: Double($0 % 10))
    }
    let summed = HomeDashboard.downsample(points, bucket: 600, rule: .sum)
    #expect(summed.map(\.value) == [45, 45])
    #expect(summed.first?.minute == base)
    #expect(HomeDashboard.downsample(points, bucket: 600, rule: .maximum).map(\.value) == [9, 9])
    #expect(HomeDashboard.downsample(points, bucket: 600, rule: .mean).map(\.value) == [4.5, 4.5])
    // A bucket no minute fell in is a gap, not a zero.
    let gappy = [points[0], MetricPoint(minute: base.addingTimeInterval(3_600), value: 1)]
    #expect(HomeDashboard.downsample(gappy, bucket: 600, rule: .sum).count == 2)
    #expect(HomeDashboard.rollup(for: .socketClients) == .maximum)
    #expect(HomeDashboard.rollup(for: .memoryMegabytes) == .mean)
  }

  @Test("Availability counts overlapping spans once and an open span up to now")
  func availabilityShare() {
    let start = Date(timeIntervalSince1970: 0)
    let now = Date(timeIntervalSince1970: 1_000)
    func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }
    let spans = [
      AvailabilitySpan(id: 1, subject: .server, start: start, end: at(400)),
      // Overlaps the first by 100 seconds.
      AvailabilitySpan(id: 2, subject: .server, start: at(300), end: at(500)),
      // Still open.
      AvailabilitySpan(id: 3, subject: .server, start: Date(timeIntervalSince1970: 800), end: nil),
      AvailabilitySpan(id: 4, subject: .messagesHelper, start: start, end: now),
    ]
    #expect(HomeDashboard.availability(spans, subject: .server, from: start, to: now) == 0.7)
    #expect(HomeDashboard.availability(spans, subject: .faceTimeHelper, from: start, to: now) == 0)
    #expect(HomeDashboard.availability(spans, subject: .server, from: now, to: now) == nil)
  }

  @Test("The Private API tile names which helpers are up")
  func privateAPIHelpers() {
    #expect(
      HomeDashboard.privateAPITile(.connected, connected: .messages).detail
        == "Messages only")
    #expect(
      HomeDashboard.privateAPITile(.connected, connected: [.messages, .faceTime]).detail
        == "Messages and FaceTime")
  }

  @Test("Uptime reads in at most two units")
  func uptimeText() {
    #expect(HomeDashboard.uptime(30) == "Just started")
    #expect(!HomeDashboard.uptime(3 * 86_400 + 4 * 3_600 + 5 * 60).isEmpty)
  }

  @Test("A degraded service that measures its progress is in flight, not a problem")
  func measuredDegradedIsInFlight() {
    let rollup = HomeDashboard.rollup(
      [
        ServiceIdentifier("app.example.indexer"): .degraded(
          reason: "building the search index, 41,499 messages so far", progress: 0.4),
        ServiceIdentifier("app.example.proxy"): .degraded(reason: "rate limited"),
      ]
    ) { $0.rawValue }
    #expect(rollup.starting == 1)
    #expect(rollup.problems.map(\.id) == ["app.example.proxy"])
    #expect(rollup.tone == .attention)
  }

  @Test("A relative age moves once a minute and never mentions seconds")
  func relativeAgeIsToTheMinute() {
    let minute = Date(timeIntervalSince1970: 1_700_000_040)
    let now = minute.addingTimeInterval(50)
    // Same minute, different seconds: the same string.
    #expect(
      HomeDashboard.relative(minute.addingTimeInterval(5), to: now)
        == HomeDashboard.relative(minute.addingTimeInterval(45), to: now))
    #expect(!HomeDashboard.relative(minute.addingTimeInterval(5), to: now).contains("second"))
    // A minute earlier reads differently from the current minute.
    #expect(
      HomeDashboard.relative(minute.addingTimeInterval(-30), to: now)
        != HomeDashboard.relative(minute.addingTimeInterval(5), to: now))
    // And the future is not the past.
    #expect(
      HomeDashboard.relative(now.addingTimeInterval(3_600), to: now)
        != HomeDashboard.relative(now.addingTimeInterval(-3_600), to: now))
  }

  @Test("A clock reading handed to a card is dropped to the minute")
  func minuteDropsSeconds() {
    let date = Date(timeIntervalSince1970: 1_700_000_059)
    #expect(HomeDashboard.minute(date) == Date(timeIntervalSince1970: 1_700_000_040))
    // Equal within the minute, which is what lets SwiftUI skip the card.
    #expect(
      HomeDashboard.minute(date) == HomeDashboard.minute(date.addingTimeInterval(-19)))
    #expect(HomeDashboard.minute(date) != HomeDashboard.minute(date.addingTimeInterval(41)))
  }

  // MARK: - Layout

  @Test("The grid adds columns while they fit, and never more than there are cards")
  func equalHeightGridColumns() {
    func columns(_ width: CGFloat, _ items: Int) -> Int {
      EqualHeightGrid.columns(
        for: width, minimumColumnWidth: 380, spacing: 16, itemCount: items)
    }
    #expect(columns(700, 6) == 1)
    #expect(columns(776, 6) == 2)  // two 380s and one gap, exactly
    #expect(columns(1100, 6) == 2)
    #expect(columns(1100, 1) == 1)
    #expect(columns(100, 6) == 1)  // never zero, however narrow
  }
}
