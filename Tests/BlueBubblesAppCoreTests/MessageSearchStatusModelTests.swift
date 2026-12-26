//  MessageSearchStatusModelTests
//  The Message Search section's read and Rebuild, against a scripted index.
//
//  What is asserted is the order the read asks its questions in (the switch, then the
//  indexer's health, then the store), that a store which will not answer says so rather than
//  drawing a count of zero, and that Rebuild is busy while it runs, reads again after a request
//  that was made, and says why under the button when one was refused.

import BBCore
import BBIMessage
import BBServiceKit
import BBTestCore
import BlueBubblesAppCore
import Foundation
import Testing
import os

@Suite("Message search status model")
@MainActor
struct MessageSearchStatusModelTests {

  /// An index that answers from fixed values and records what it was asked.
  final class ScriptedIndex: MessageSearchIndex, Sendable {
    struct State {
      var availability: SearchIndexStore.Availability = .available
      var complete = true
      var count = 1_200
      var readFails = false
      var rebuildFails = false
      var asked: [String] = []
    }
    let state = OSAllocatedUnfairLock(initialState: State())

    var lastAvailability: SearchIndexStore.Availability {
      get async { state.withLock { $0.availability } }
    }
    func isBackfillComplete() async throws -> Bool {
      try state.withLock { state in
        state.asked.append("complete")
        if state.readFails { throw StandInError() }
        return state.complete
      }
    }
    func indexedCount() async throws -> Int {
      state.withLock { state in
        state.asked.append("count")
        return state.count
      }
    }
    func requestRebuild() async throws {
      try state.withLock { state in
        state.asked.append("rebuild")
        if state.rebuildFails { throw StandInError() }
      }
    }
  }

  struct StandInError: Error, LocalizedError {
    var errorDescription: String? { "The index file is locked." }
  }

  private func model(
    enabled: Bool? = true, health: ServiceHealth? = .running, index: ScriptedIndex?
  ) -> MessageSearchStatusModel {
    MessageSearchStatusModel(
      doors: .init(
        isEnabled: {
          guard let enabled else { throw ServerNotRunning() }
          return enabled
        },
        health: { health },
        index: { index }))
  }

  @Test("A finished index reports its count")
  func ready() async {
    let index = ScriptedIndex()
    let page = model(index: index)
    await page.refresh()
    #expect(page.isEnabled == true)
    #expect(page.status == .ready(indexed: 1_200))
  }

  @Test("A backfill still running is building, not ready")
  func building() async {
    let index = ScriptedIndex()
    index.state.withLock { $0.complete = false }
    let page = model(index: index)
    await page.refresh()
    #expect(page.status == .building(indexed: 1_200))
  }

  @Test("A store that will not answer says so, rather than drawing zero")
  func unreadable() async {
    let index = ScriptedIndex()
    index.state.withLock { $0.readFails = true }
    let page = model(index: index)
    await page.refresh()
    #expect(page.status == .unreadable("The index file is locked."))
  }

  @Test("An old SQLite is unsupported, and the store is not asked for a count")
  func unsupported() async {
    let index = ScriptedIndex()
    index.state.withLock { $0.availability = .unsupported(reason: "SQLite is too old.") }
    let page = model(index: index)
    await page.refresh()
    #expect(page.status == .unsupported(reason: "SQLite is too old."))
    #expect(index.state.withLock { $0.asked }.isEmpty)
  }

  @Test("An indexer that is not running is said before the store is read")
  func notRunningComesFirst() async {
    let index = ScriptedIndex()
    let page = model(
      health: .waiting(reason: "Needs Full Disk Access.", on: .permission), index: index)
    await page.refresh()
    #expect(page.status == .notRunning)
    #expect(index.state.withLock { $0.asked }.isEmpty)
  }

  @Test("With no server nothing is known, and nothing is drawn")
  func noServer() async {
    let page = model(enabled: nil, index: nil)
    await page.refresh()
    #expect(page.isEnabled == nil)
    #expect(page.status == nil)
  }

  @Test("Switched off, there is no status to draw")
  func switchedOff() async {
    let index = ScriptedIndex()
    let page = model(enabled: false, health: .inactive(reason: "Switched off."), index: index)
    await page.refresh()
    #expect(page.isEnabled == false)
    #expect(page.status == nil)
    #expect(index.state.withLock { $0.asked }.isEmpty)
  }

  @Test("Rebuild asks for the walk, then reads again")
  func rebuildRereads() async {
    let index = ScriptedIndex()
    let page = model(index: index)
    await page.refresh()
    index.state.withLock {
      $0.asked = []
      $0.complete = false
      $0.count = 0
    }

    await page.rebuild()

    #expect(index.state.withLock { $0.asked } == ["rebuild", "complete", "count"])
    #expect(page.status == .building(indexed: 0))
    #expect(page.runner.outcome == nil)
    #expect(!page.runner.isRunning)
  }

  @Test("A refused rebuild says why under the button, and leaves the status as it was")
  func rebuildRefused() async {
    let index = ScriptedIndex()
    let page = model(index: index)
    await page.refresh()
    index.state.withLock {
      $0.asked = []
      $0.rebuildFails = true
    }

    await page.rebuild()

    #expect(page.runner.failure == "The index file is locked.")
    #expect(page.status == .ready(indexed: 1_200))
    #expect(index.state.withLock { $0.asked } == ["rebuild"])
  }

  @Test("Rebuild with no server is refused in words, not silently")
  func rebuildWithoutServer() async {
    let page = model(index: nil)
    await page.rebuild()
    #expect(page.runner.failure == ServerNotRunning().body)
  }

  @Test("Rebuild is busy while the request is in flight")
  func rebuildIsBusy() async throws {
    let (held, release) = AsyncStream<Void>.makeStream()
    let page = MessageSearchStatusModel(
      doors: .init(
        isEnabled: { true }, health: { .running },
        index: { HeldIndex(held: held) }))
    let rebuild = Task { @MainActor in await page.rebuild() }
    try await waitUntil("the rebuild request to start") { page.runner.isRunning }
    release.yield()
    await rebuild.value
    #expect(!page.runner.isRunning)
  }

  // MARK: - The health rule

  @Test("Which healths mean there is no index to read")
  func blockedByService() {
    let blocked: [ServiceHealth] = [
      .inactive(reason: "x"), .failed(reason: "x"), .waiting(reason: "x", on: .permission),
      .waiting(reason: "x", on: .person),
    ]
    let readable: [ServiceHealth?] = [
      .running, .starting, .stopped, .degraded(reason: "x", progress: 0.4),
      .waiting(reason: "x", on: .queued), nil,
    ]
    for health in blocked {
      #expect(MessageSearchStatus.blockedByService(health, enabled: true), "\(health)")
      #expect(!MessageSearchStatus.blockedByService(health, enabled: false), "\(health)")
    }
    for health in readable {
      #expect(
        !MessageSearchStatus.blockedByService(health, enabled: true),
        "\(String(describing: health))")
    }
  }
}

/// An index whose rebuild request waits until the test releases it.
private struct HeldIndex: MessageSearchIndex {
  let held: AsyncStream<Void>
  var lastAvailability: SearchIndexStore.Availability { get async { .available } }
  func isBackfillComplete() async throws -> Bool { true }
  func indexedCount() async throws -> Int { 0 }
  func requestRebuild() async throws {
    for await _ in held { break }
  }
}
