//  HomeModel
//  What Home has read, kept while another page is showing.
//
//  Held by `AppModel` for the reason `FirebaseSetupModel` is: anything a view holds in
//  `@State` dies when the detail column shows another page, and Home's reads are the most
//  expensive the app makes. The totals count every message in `chat.db`, the media breakdown
//  groups every attachment, and the activity section reads a month of messages three ways.
//  On a Mac with years of messages that is long enough to watch, and it ran on EVERY visit,
//  because a page's `.task(id:)` fires on every appearance, not only when its id moves.
//
//  So the reads live here and record when they ran (`ReadFreshness`), PER CARD. Coming back
//  to Home shows what was read last time, and reads again only what is older than
//  `maximumAge`, or whose own key has moved (`Visit.key(for:)`: the phase for every card,
//  and the two table versions for Delivery alone, so a device registering does not re-count
//  every message for the Library card), or everything, when the person presses Refresh.
//  Nothing here keeps time: the age is measured on arrival. The ranges live here too, so the
//  segment picked before navigating away is the segment showing on return.
//
//  Two kinds of read, and they fail differently. The activity and server-history sections
//  are `ScreenModel`s, whose content IS the read and which say when it failed. The glance
//  (the summary cards) is read here directly and concurrently, each value assigned as it
//  lands: a value that could not be read renders as `-` and wants no banner, because the
//  summary's own page reads the same thing through a `ScreenModel` and shows the failure
//  there. While a glance read is in flight, a card whose values have not arrived is a
//  `Skeleton` (`isLoading(_:)`); a card whose read FAILED stops being one the moment the read
//  finishes, so nothing is a skeleton forever, and a Refresh over values already on screen
//  never turns them back into one.

import BBAppStore
import BBInterfaces
import BBMetrics
import BBSettings
import BlueBubblesAppCore
import BlueBubblesServerCore
import Foundation
import Observation

@MainActor
@Observable
final class HomeModel {

  /// How old a read may be before a visit reads again.
  static let maximumAge: TimeInterval = 30 * 60

  /// The reads behind the summary cards.
  struct Glance: Equatable {
    var totals: AdminInterface.Totals?
    var media: HomeDashboard.MediaBreakdown?
    var chats: ChatInterface.ChatCounts?
    var schedule: HomeDashboard.ScheduleSummary?
    var push: HomeDashboard.PushSummary?
    var webhooksRegistered: Int?

    /// A card on Home that draws from the glance. The unit a skeleton is decided for, and
    /// the unit freshness is kept for: a card reveals when ITS values are in, and is re-read
    /// when ITS key moves.
    enum Card: CaseIterable {
      case delivery, schedule, library
    }

    /// Whether everything `card` draws has been read.
    func hasArrived(_ card: Card) -> Bool {
      switch card {
      case .delivery: push != nil && webhooksRegistered != nil
      case .schedule: schedule != nil
      case .library: totals != nil && media != nil && chats != nil
      }
    }

    /// The placeholder the page draws, built once. Its dates are frozen at first use, which
    /// is fine for a value that is only ever drawn redacted; what it must not be is a NEW
    /// value on every body, which is what `placeholder(now: .now)` in a view was, and a
    /// new value means every card under it is re-evaluated on every sample.
    @MainActor static let sample = placeholder(now: .now)

    /// What a skeleton is drawn from: a glance the size of a typical install's, with every
    /// row a card adds once a value is present (media, per-service chats, a last-active
    /// device), so the skeleton is the loaded height. Realistic magnitudes rather than
    /// zeros, because redacted text is as wide as the text it hides.
    static func placeholder(now: Date) -> Glance {
      Glance(
        totals: AdminInterface.Totals(
          handles: 210, messages: 12_480, chats: 96, attachments: 3_150),
        media: HomeDashboard.MediaBreakdown(images: 2_400, videos: 310, audio: 120, locations: 40),
        chats: ChatInterface.ChatCounts(breakdown: ["iMessage": 80, "SMS": 16]),
        schedule: HomeDashboard.ScheduleSummary(
          pending: 2, failed: 0, nextDue: now.addingTimeInterval(3_600)),
        push: HomeDashboard.PushSummary(
          devices: 2,
          mostRecent: HomeDashboard.PushSummary.Recent(
            name: "iPhone", at: now.addingTimeInterval(-300))),
        webhooksRegistered: 1)
    }
  }

  /// What a visit reads for. The phase, because nothing can be read until the server is
  /// running; the two table versions, because a device registering or a webhook being added
  /// happens while this page is open and neither is otherwise an event this page sees.
  struct Visit: Hashable {
    var phase: ServerPhase
    var pushDevices: Int
    var webhooks: Int

    /// What one card's reads depend on. Only Delivery follows the two versions: the other
    /// two cards' key is the phase alone, so a device registering re-reads two small tables
    /// and not every message in `chat.db`.
    func key(for card: Glance.Card) -> Visit {
      switch card {
      case .delivery: self
      case .schedule, .library: Visit(phase: phase, pushDevices: 0, webhooks: 0)
      }
    }
  }

  private(set) var glance = Glance()

  /// How much of the page is shown.
  ///
  /// `.basic` is the attention rows, the tiles and the summary cards. `.advanced` adds the
  /// message-activity and server-history sections: the charts, and the `chat.db` and
  /// `metric_minute` reads behind them, which run only while those sections are on screen.
  /// The case is the identity; `title` is what the segment says, and the raw value is the
  /// spelling `Settings.homeDetail` stores, so neither can be renamed by accident of the
  /// other.
  enum Detail: String, CaseIterable, Identifiable {
    case basic, advanced

    var id: Self { self }

    var title: String {
      switch self {
      case .basic: "Basic"
      case .advanced: "Advanced"
      }
    }
  }

  /// Persisted per server as `Settings.homeDetail`, the way `OnboardingModel` keeps its
  /// state: mirrored here because the view reads it synchronously, seeded by `attach`, and
  /// written back when the person changes it. Basic until a store says otherwise, and on a
  /// server that has never been asked.
  var detail: Detail = .basic {
    didSet { persistDetail() }
  }

  /// The server's settings, once there is storage. Nil before `attach`.
  @ObservationIgnored private var store: SettingsStore?
  /// What the reads go through, while the server is running. Nil is "no server", which every
  /// read answers with nothing.
  @ObservationIgnored private var reads: HomeReads?
  /// True while `attach` is seeding, so loading the value does not write it straight back.
  @ObservationIgnored private var isLoadingDetail = false
  /// Writes the depth back in the order it was chosen; see `PreferenceWriter`.
  @ObservationIgnored private let detailWriter = PreferenceWriter<String>()

  var activityRange: HomeDashboard.FlowRange = .month
  var historyRange: HomeDashboard.HistoryRange = .hour

  /// The two sections' screens. Lazy, because their read closures need `self`, which an
  /// initializer cannot hand out until every stored property is set. Ignored by observation
  /// because each is an observable object of its own; what a view follows is its `state`.
  @ObservationIgnored private(set) lazy var activity = ScreenModel<HomeActivity> {
    [weak self] in try await self?.readActivity()
  }
  @ObservationIgnored private(set) lazy var serverHistory = ScreenModel<HomeServerHistory> {
    [weak self] in try await self?.readServerHistory()
  }

  /// True while Refresh is running, so the button disables itself.
  private(set) var isRefreshing = false

  /// Glance reads in flight. A count rather than a flag because a Refresh and a visit's own
  /// read can overlap, and the second to finish must not clear what the first still owes.
  private var glanceReadsInFlight = 0

  /// When each card's values were last read, and for what key. Absent until read.
  private var glanceFreshness: [Glance.Card: ReadFreshness] = [:]

  /// When the OLDEST value on screen was read, or nil until every card has been read once.
  /// For the "Updated … ago" beside Refresh: the age of the page is the age of the stalest
  /// thing on it.
  var glanceReadAt: Date? {
    let dates = Glance.Card.allCases.compactMap { glanceFreshness[$0]?.readAt }
    guard dates.count == Glance.Card.allCases.count else { return nil }
    return dates.min()
  }

  /// Whether `card` is a skeleton: a read is in flight and the card's own values are not
  /// back yet. Nothing in flight (a stopped server, a visit still inside `maximumAge`) is
  /// never a skeleton, and a value already on screen is never one either.
  func isLoading(_ card: Glance.Card) -> Bool {
    glanceReadsInFlight > 0 && !glance.hasArrived(card)
  }

  init() {}

  // MARK: - The depth preference

  /// Reads this server's depth. Attached as soon as storage is open, with the onboarding
  /// state, so the page shows the depth the person chose before the server is even running.
  func attach(_ store: SettingsStore) async {
    self.store = store
    isLoadingDetail = true
    defer { isLoadingDetail = false }
    detail = Detail(rawValue: await store.get(Settings.homeDetail)) ?? .basic
  }

  /// Hands over what the reads go through, once the server is running.
  func attach(reads: HomeReads) {
    self.reads = reads
  }

  /// Incremented on `clear()` so a `readGlance` that finishes after a stop or detach drops
  /// its stale results instead of overwriting cleared state.
  private var glanceGeneration = 0

  /// Lets go of the storage and the reads, and drops everything read, so a stopped server
  /// shows nothing stale. Attached twice (storage first, the reads once the server is up),
  /// so detached twice; the second finds nothing left.
  func detach() async {
    await detailWriter.settled()
    store = nil
    reads = nil
    clear()
  }

  private func persistDetail() {
    guard !isLoadingDetail, let store else { return }
    // `trySet`: a preference that did not stick is logged there, and is not worth an alert.
    detailWriter.submit(detail.rawValue) { value in
      await asOperator { _ = await store.trySet(Settings.homeDetail, to: value) }
    }
  }

  // MARK: - Visiting

  /// What a visit to Home does: reads the cards whose key moved or whose values are older
  /// than `maximumAge`, and nothing when none is.
  ///
  func load(for visit: Visit) async {
    guard let reads, visit.phase.isRunning else {
      clear()
      return
    }
    let stale = Glance.Card.allCases.filter { card in
      !(glanceFreshness[card] ?? ReadFreshness())
        .isFresh(for: visit.key(for: card), within: Self.maximumAge)
    }
    guard !stale.isEmpty else { return }
    await readGlance(reads, cards: Set(stale), recording: visit)
  }

  /// Reads everything on screen again now. The Refresh button.
  func refresh() async {
    guard let reads, !isRefreshing else { return }
    isRefreshing = true
    defer { isRefreshing = false }
    guard detail == .advanced else {
      await readGlance(reads, cards: Set(Glance.Card.allCases), recording: nil)
      return
    }
    // Together, as the visits run them: three independent reads on two databases. The two
    // sections only when they are showing; their own `.reloads` reads them when they next
    // are.
    async let activityRead: Void = activity.reload()
    async let historyRead: Void = serverHistory.reload()
    await readGlance(reads, cards: Set(Glance.Card.allCases), recording: nil)
    _ = await (activityRead, historyRead)
  }

  /// Drops everything read, so a stopped server shows nothing stale. The depth is a
  /// preference, not a read, and stays.
  func clear() {
    glanceGeneration &+= 1
    glance = Glance()
    glanceFreshness = [:]
    activity.clear()
    serverHistory.clear()
  }

  // MARK: - The reads

  private func readActivity() async throws -> HomeActivity? {
    try await reads?.activity(activityRange)
  }

  private func readServerHistory() async throws -> HomeServerHistory? {
    try await reads?.serverHistory(historyRange)
  }

  /// One glance value, back from its read.
  private enum Landed: Sendable {
    case totals(AdminInterface.Totals)
    case webhooksRegistered(Int)
    case schedule(HomeDashboard.ScheduleSummary)
    case push(HomeDashboard.PushSummary)
    case media(HomeDashboard.MediaBreakdown)
    case chats(ChatInterface.ChatCounts)
  }

  /// Straight through the interfaces layer, in-process: the same objects the HTTP
  /// controllers call, behind the doors `HomeReads` opens.
  ///
  /// Only the reads `cards` need, all at once, and each value assigned the moment it lands,
  /// so a card reveals as soon as its own values are in and only the Library card waits on
  /// the slowest read (the totals, on a large `chat.db`). Safe to run together: every door
  /// is `Sendable`, and the activity section already reads `chat.db` three ways at once. A
  /// read that failed, or was canceled because the person left mid-visit, keeps the value
  /// already showing rather than replacing it with `-`, and its card is not recorded as
  /// fresh, so the next visit reads it again.
  private func readGlance(_ reads: HomeReads, cards: Set<Glance.Card>, recording visit: Visit?)
    async
  {
    let generation = glanceGeneration
    glanceReadsInFlight += 1
    defer { glanceReadsInFlight -= 1 }

    // Behind the database gate, because these need chat.db and the counts do not.
    let library = cards.contains(.library) ? await reads.library() : nil

    var failed = Set<Glance.Card>()
    await withTaskGroup(of: (Glance.Card, Landed?).self) { group in
      if cards.contains(.library), let totals = reads.totals {
        group.addTask { (.library, await Self.attempt { .totals(try await totals()) }) }
      }
      if cards.contains(.delivery), let webhooks = reads.webhooksRegistered {
        group.addTask {
          (.delivery, await Self.attempt { .webhooksRegistered(try await webhooks()) })
        }
      }
      if cards.contains(.schedule), let schedule = reads.schedule {
        group.addTask { (.schedule, await Self.attempt { .schedule(try await schedule()) }) }
      }
      if cards.contains(.delivery), let push = reads.push {
        group.addTask { (.delivery, await Self.attempt { .push(try await push()) }) }
      }
      if let library {
        group.addTask { (.library, await Self.attempt { .media(try await library.media()) }) }
        group.addTask { (.library, await Self.attempt { .chats(try await library.chats()) }) }
      }
      for await (card, landed) in group {
        guard generation == glanceGeneration else { continue }
        switch landed {
        case .totals(let totals)?: glance.totals = totals
        case .webhooksRegistered(let count)?: glance.webhooksRegistered = count
        case .schedule(let schedule)?: glance.schedule = schedule
        case .push(let push)?: glance.push = push
        case .media(let media)?: glance.media = media
        case .chats(let chats)?: glance.chats = chats
        case nil: failed.insert(card)
        }
      }
    }
    guard generation == glanceGeneration else { return }
    for card in cards where !failed.contains(card) {
      glanceFreshness[card, default: ReadFreshness()].record(visit.map { $0.key(for: card) })
    }
  }

  /// One read, or nil if it threw. Cancellation is a throw like any other here: the visit
  /// that was cut short records nothing, and the next one reads.
  private nonisolated static func attempt(
    _ read: @Sendable () async throws -> Landed
  ) async -> Landed? {
    do {
      return try await read()
    } catch {
      return nil
    }
  }
}

/// What Home's reads go through: one door per read, and nothing else.
///
/// Handed to `HomeModel` once the server is up and dropped when it stops, so it lives exactly
/// as long as the server it reads. That is the one way a facade may be held: a copy kept past
/// a restart would read a server that has gone.
///
/// Doors rather than the server types they open (`AdminInterface`, `ScheduleInterface`,
/// `DeviceRepository`, `ServerMetrics`), so a test hands `HomeModel` reads that count their
/// calls and drives `load(for:)` without a server (`HomeModelTests`); `live` is the one place
/// that knows which server type answers each. A door is nil when the server has nothing to
/// answer it with, which the card shows as `-`.
struct HomeReads: Sendable {

  /// The two `chat.db` reads behind the Library card, opened together because they need
  /// the Messages database and the totals do not.
  struct Library: Sendable {
    var media: @Sendable () async throws -> HomeDashboard.MediaBreakdown
    var chats: @Sendable () async throws -> ChatInterface.ChatCounts
  }

  var totals: (@Sendable () async throws -> AdminInterface.Totals)?
  var webhooksRegistered: (@Sendable () async throws -> Int)?
  var schedule: (@Sendable () async throws -> HomeDashboard.ScheduleSummary)?
  var push: (@Sendable () async throws -> HomeDashboard.PushSummary)?
  /// Resolved per visit, nil while the Messages database is not open: what is behind it is
  /// replaced while the server runs.
  var library: @Sendable () async -> Library?
  /// The activity section's read; nil while the Messages database is not open.
  var activity: @Sendable (HomeDashboard.FlowRange) async throws -> HomeActivity?
  /// The server-history section's read; nil with no metrics.
  var serverHistory: @Sendable (HomeDashboard.HistoryRange) async throws -> HomeServerHistory?
}

extension HomeReads {

  /// Each door over the running server's own type.
  static func live(
    admin: AdminInterface?, messaging: MessagingAccess, pushDevices: DeviceRepository?,
    metrics: ServerMetrics?
  ) -> HomeReads {
    var reads = HomeReads(
      library: {
        guard let interfaces = await messaging.interfaces() else { return nil }
        return Library(
          media: {
            HomeDashboard.MediaBreakdown(counts: try await interfaces.attachment.mediaCounts())
          },
          chats: { try await interfaces.chat.countByService() })
      },
      activity: { range in try await Self.activity(range: range, messaging: messaging) },
      serverHistory: { range in try await Self.serverHistory(range: range, metrics: metrics) })
    if let admin {
      reads.totals = { try await admin.counts() }
      reads.webhooksRegistered = { try await admin.webhooks().count }
    }
    if let scheduling = messaging.scheduling {
      reads.schedule = {
        let rows = try await scheduling.list()
        return HomeDashboard.schedule(rows.map { ($0.status, $0.scheduledFor) })
      }
    }
    if let pushDevices {
      reads.push = {
        let devices = try await pushDevices.all()
        return HomeDashboard.push(devices.map { ($0.name, $0.lastActive) })
      }
    }
    return reads
  }

  /// The activity section's read.
  ///
  /// `displayNames` is a glance: a name that could not be resolved falls back to the
  /// address, which is what the section shows anyway on a server without contact access. The
  /// two chat.db reads are the content and throw.
  private static func activity(
    range: HomeDashboard.FlowRange, messaging: MessagingAccess
  ) async throws -> HomeActivity? {
    guard let interfaces = await messaging.interfaces() else { return nil }
    async let flow = interfaces.message.flow(days: range.daysToRead)
    async let chats = interfaces.message.busiestChats(days: range.days, limit: 5)
    async let newChats = interfaces.message.newChats(days: range.days, limit: 5)
    let (readFlow, readChats, readNewChats) = try await (flow, chats, newChats)
    let addresses = Array(
      Set(readChats.flatMap(\.participants) + readNewChats.flatMap(\.participants)))
    let contacts = messaging.contactInterface
    let names =
      addresses.isEmpty
      ? [:] : ((try? await contacts?.reader.displayNames(for: addresses)) ?? [:])
    return HomeActivity(
      flow: readFlow, chats: readChats, newChats: readNewChats, contactNames: names)
  }

  /// The server-history section's read: the availability timeline, and the charted series
  /// for any window longer than the hour the live ring already holds.
  private static func serverHistory(
    range: HomeDashboard.HistoryRange, metrics: ServerMetrics?
  ) async throws -> HomeServerHistory? {
    guard let metrics else { return nil }
    let now = Date()
    let spans = try await metrics.availability(
      since: now.addingTimeInterval(-HomeServerHistory.availabilityWindow))
    guard range != .hour else { return HomeServerHistory(series: [:], spans: spans) }
    var series: [MetricKey: [MetricPoint]] = [:]
    let since = now.addingTimeInterval(-range.duration)
    for metric in HomeServerHistory.charted {
      series[metric] = try await metrics.history(metric, since: since)
    }
    return HomeServerHistory(series: series, spans: spans)
  }
}
