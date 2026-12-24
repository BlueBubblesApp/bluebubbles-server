//  HomeModelTests
//  What a visit to Home reads, and what it leaves alone.
//
//  `HomeModel.load(for:)` decides per card whether a read is due: never with the server
//  stopped, every card on the first visit, none on a visit inside `maximumAge` with the same
//  key, only Delivery when a table version moved, and again for a card whose read failed.
//  Until `HomeReads` was a set of doors this could not be driven without a server; here each
//  door counts its calls, so the test asserts which reads ran rather than what the page
//  happened to draw.

import BBInterfaces
import Foundation
import Testing

@testable import BlueBubblesApp
@testable import BlueBubblesAppCore

@Suite("Home visits")
@MainActor
struct HomeModelTests {

  /// How many times each door was opened.
  private actor Calls {
    var counts: [String: Int] = [:]
    /// Doors that throw on their next call, then answer normally.
    var failNext: Set<String> = []

    func note(_ door: String) throws {
      counts[door, default: 0] += 1
      if failNext.remove(door) != nil { throw Refused() }
    }
    func fail(_ door: String) { failNext.insert(door) }
    func count(_ door: String) -> Int { counts[door] ?? 0 }
    func reset() { counts = [:] }
  }

  private struct Refused: Error {}

  private static func reads(_ calls: Calls) -> HomeReads {
    HomeReads(
      totals: {
        try await calls.note("totals")
        return AdminInterface.Totals(handles: 1, messages: 2, chats: 3, attachments: 4)
      },
      webhooksRegistered: {
        try await calls.note("webhooks")
        return 1
      },
      schedule: {
        try await calls.note("schedule")
        return HomeDashboard.ScheduleSummary(pending: 1, failed: 0, nextDue: nil)
      },
      push: {
        try await calls.note("push")
        return HomeDashboard.PushSummary(devices: 0, mostRecent: nil)
      },
      library: {
        try? await calls.note("library")
        return HomeReads.Library(
          media: {
            try await calls.note("media")
            return HomeDashboard.MediaBreakdown(images: 0, videos: 0, audio: 0, locations: 0)
          },
          chats: {
            try await calls.note("chats")
            return ChatInterface.ChatCounts(breakdown: [:])
          })
      },
      activity: { _ in nil },
      serverHistory: { _ in nil })
  }

  private static let glanceDoors = ["totals", "webhooks", "schedule", "push", "media", "chats"]

  private static func counts(_ calls: Calls) async -> [String: Int] {
    var counts: [String: Int] = [:]
    for door in glanceDoors { counts[door] = await calls.count(door) }
    return counts
  }

  private static let running = HomeModel.Visit(phase: .running, pushDevices: 0, webhooks: 0)

  @Test("With the server stopped, a visit reads nothing and shows nothing")
  func stoppedReadsNothing() async {
    let calls = Calls()
    let home = HomeModel()
    home.attach(reads: Self.reads(calls))

    await home.load(for: HomeModel.Visit(phase: .idle, pushDevices: 0, webhooks: 0))

    #expect(await Self.counts(calls).values.allSatisfy { $0 == 0 })
    #expect(home.glance == HomeModel.Glance())
  }

  @Test("The first visit reads every card once, and a second inside the age reads none")
  func firstVisitThenFresh() async {
    let calls = Calls()
    let home = HomeModel()
    home.attach(reads: Self.reads(calls))

    await home.load(for: Self.running)
    #expect(
      await Self.counts(calls) == Dictionary(uniqueKeysWithValues: Self.glanceDoors.map { ($0, 1) })
    )
    let arrived = Glance.Card.allCases.filter { home.glance.hasArrived($0) }
    #expect(arrived == Glance.Card.allCases)
    #expect(home.glanceReadAt != nil)

    await calls.reset()
    await home.load(for: Self.running)
    #expect(await Self.counts(calls).values.allSatisfy { $0 == 0 }, "everything is still fresh")
  }

  @Test("A device registering re-reads Delivery alone, not every message in chat.db")
  func versionMoveReadsOnlyDelivery() async {
    let calls = Calls()
    let home = HomeModel()
    home.attach(reads: Self.reads(calls))
    await home.load(for: Self.running)
    await calls.reset()

    await home.load(for: HomeModel.Visit(phase: .running, pushDevices: 1, webhooks: 0))

    #expect(await calls.count("push") == 1)
    #expect(await calls.count("webhooks") == 1)
    #expect(await calls.count("totals") == 0)
    #expect(await calls.count("schedule") == 0)
    #expect(await calls.count("media") == 0)
  }

  @Test("A card whose read failed is read again on the next visit; the others are not")
  func failedCardIsNotFresh() async {
    let calls = Calls()
    await calls.fail("schedule")
    let home = HomeModel()
    home.attach(reads: Self.reads(calls))

    await home.load(for: Self.running)
    #expect(home.glance.schedule == nil, "a failed read leaves the card without a value")
    #expect(!home.isLoading(.schedule), "and not a skeleton once the read has finished")
    await calls.reset()

    await home.load(for: Self.running)
    #expect(await calls.count("schedule") == 1)
    #expect(await calls.count("totals") == 0)
    #expect(await calls.count("push") == 0)
    #expect(home.glance.schedule != nil)
  }

  @Test("Refresh reads every card again, whatever is fresh")
  func refreshReadsEverything() async {
    let calls = Calls()
    let home = HomeModel()
    home.attach(reads: Self.reads(calls))
    await home.load(for: Self.running)
    await calls.reset()

    await home.refresh()

    #expect(
      await Self.counts(calls) == Dictionary(uniqueKeysWithValues: Self.glanceDoors.map { ($0, 1) })
    )
  }

  private typealias Glance = HomeModel.Glance
}
