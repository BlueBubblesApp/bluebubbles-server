//  ScreenModelTests
//  The load half of an administration screen, tested without a server.
//
//  This is what the view-model tier is FOR. Left in a private method inside a `View` struct
//  and rewritten per screen, none of these behaviors can be exercised at all, which is how
//  a screen ships with an error view nothing ever assigns to, or reads a list with
//  `(try? …) ?? []` and turns "the server refused" into "there are none".
//
//  The cases below are the ones that are easy to get wrong, written as assertions:
//
//    - a read that throws must produce a message, not an empty collection
//    - a FAILED REFRESH must keep the value already on screen
//    - an action failure must not replace the list with an error state
//    - "the server is not running" must not be reported as an error
//    - a read that finishes after a newer one must not overwrite it
//
//  See `Sources/BlueBubblesAppCore/Models/ScreenModel.swift`.

import BBCore
import BBTestCore
import BlueBubblesAppCore
import Foundation
import Testing

@Suite("Screen model")
@MainActor
struct ScreenModelTests {

  /// A failure with a sentence of its own, which `DiagnosticText` must prefer over
  /// `String(describing:)`.
  private struct Refused: BBError {
    var code = "test.refused"
    var domain = Subsystem(rawValue: "Test")
    var title = "Refused"
    var body = "The server refused to answer."
  }

  private struct Unlabeled: Error {}

  /// A mutable flag the read closure can consult.
  ///
  /// A captured `var` mutated afterwards is a concurrency warning: the closure is
  /// `@Sendable`, so the value it captured and the one the test goes on changing are not
  /// the same storage. A reference is.
  private final class Flag: @unchecked Sendable {
    var isSet: Bool
    init(_ isSet: Bool) { self.isSet = isSet }
  }

  /// The same trick for the value the read returns.
  private final class Store: @unchecked Sendable {
    var values: [String]
    init(_ values: [String]) { self.values = values }
  }

  // MARK: - Reading for a key

  /// A counter the read closure bumps, so a test can say how many reads a sequence of
  /// visits cost.
  private final class Counter: @unchecked Sendable {
    var reads = 0
  }

  private static let halfHour: TimeInterval = 30 * 60

  /// The whole reason `HomeModel` exists: a page held on the model still re-read on every
  /// visit, because `.task(id:)` fires on every appearance.
  @Test("A visit inside the age with the same key reads nothing")
  func freshVisitSkipsTheRead() async {
    let counter = Counter()
    let model = ScreenModel<[String]> {
      counter.reads += 1
      return ["a"]
    }

    await model.reload(for: "k", unlessFresherThan: Self.halfHour)
    await model.reload(for: "k", unlessFresherThan: Self.halfHour)

    #expect(counter.reads == 1)
    #expect(model.state.value == ["a"])
  }

  @Test("A visit with a different key reads")
  func differentKeyReads() async {
    let counter = Counter()
    let model = ScreenModel<[String]> {
      counter.reads += 1
      return ["a"]
    }

    await model.reload(for: "k", unlessFresherThan: Self.halfHour)
    await model.reload(for: "other", unlessFresherThan: Self.halfHour)

    #expect(counter.reads == 2)
  }

  @Test("A visit past the age reads")
  func staleVisitReads() async {
    let counter = Counter()
    let model = ScreenModel<[String]> {
      counter.reads += 1
      return ["a"]
    }

    await model.reload(for: "k", unlessFresherThan: Self.halfHour)
    // An age of zero: everything is already too old.
    await model.reload(for: "k", unlessFresherThan: 0)

    #expect(counter.reads == 2)
  }

  /// A failed refresh keeps the value (`failedRefreshKeepsValue`) but must not keep its
  /// freshness, or the next visit shows the stale value for another age.
  @Test("A failed read is not fresh, so the next visit tries again")
  func failedReadIsNotFresh() async {
    let counter = Counter()
    let shouldFail = Flag(false)
    let model = ScreenModel<[String]> {
      counter.reads += 1
      if shouldFail.isSet { throw Refused() }
      return ["kept"]
    }

    await model.reload(for: "k", unlessFresherThan: Self.halfHour)
    shouldFail.isSet = true
    await model.reload()
    #expect(model.state.value == ["kept"])
    #expect(model.problem != nil)

    shouldFail.isSet = false
    await model.reload(for: "k", unlessFresherThan: Self.halfHour)

    #expect(counter.reads == 3, "the visit after a failed refresh must read again")
    #expect(model.problem == nil)
  }

  /// The Refresh button: an unkeyed read for whatever the last visit asked, after which a
  /// visit straight away must not read a third time.
  @Test("A manual reload keeps the key, so the visit after it is fresh")
  func manualReloadKeepsKey() async {
    let counter = Counter()
    let model = ScreenModel<[String]> {
      counter.reads += 1
      return ["a"]
    }

    await model.reload(for: "k", unlessFresherThan: Self.halfHour)
    await model.reload()
    await model.reload(for: "k", unlessFresherThan: Self.halfHour)

    #expect(counter.reads == 2)
  }

  @Test("An unavailable capability is never fresh")
  func unavailableIsNeverFresh() async {
    let counter = Counter()
    let model = ScreenModel<[String]> {
      counter.reads += 1
      return nil
    }

    await model.reload(for: "k", unlessFresherThan: Self.halfHour)
    await model.reload(for: "k", unlessFresherThan: Self.halfHour)

    #expect(counter.reads == 2, "nothing was loaded, so there is nothing to show instead")
    #expect(model.readAt == nil)
  }

  @Test("Clearing drops the value and the freshness")
  func clearDropsEverything() async {
    let counter = Counter()
    let model = ScreenModel<[String]> {
      counter.reads += 1
      return ["a"]
    }

    await model.reload(for: "k", unlessFresherThan: Self.halfHour)
    model.clear()
    #expect(model.state.value == nil)
    #expect(model.readAt == nil)
    if case .idle = model.state {
    } else {
      Issue.record("expected idle, got \(model.state)")
    }

    await model.reload(for: "k", unlessFresherThan: Self.halfHour)
    #expect(counter.reads == 2)
  }

  // MARK: - Reading

  @Test("A successful read loads its value")
  func readLoads() async {
    let model = ScreenModel<[String]> { ["a", "b"] }
    #expect(model.state.value == nil)

    await model.reload()

    #expect(model.state.value == ["a", "b"])
    #expect(model.problem == nil)
    #expect(!model.state.isLoading)
  }

  /// The bug this whole type exists to prevent. `(try? await …) ?? []` made this case
  /// indistinguishable from an empty result.
  @Test("A read that throws reports a message rather than an empty result")
  func readFailureIsNotEmptiness() async {
    let model = ScreenModel<[String]> { throw Refused() }

    await model.reload()

    #expect(model.state.value == nil, "a failed read must not present as a loaded empty list")
    #expect(model.problem == "The server refused to answer.")
  }

  /// `BBError.body` is written to be read by someone who is not a developer.
  /// `String(describing:)` on an error enum renders the case, escaped quotes and all.
  @Test("A failure message prefers the error's own sentence")
  func failureMessagePrefersBBErrorBody() async {
    let described = ScreenModel<Int> { throw Unlabeled() }
    await described.reload()
    #expect(described.problem != nil)

    let labeled = ScreenModel<Int> { throw Refused() }
    await labeled.reload()
    #expect(labeled.problem == "The server refused to answer.")
  }

  /// Nil is "not available yet", not "failed": the server has not started. Reporting it
  /// as an error would put a red message on every one of these pages at app launch.
  @Test("An unavailable capability stays idle rather than failing")
  func unavailableIsNotAFailure() async {
    let model = ScreenModel<[String]> { nil }

    await model.reload()

    #expect(model.problem == nil)
    #expect(model.state.value == nil)
    if case .idle = model.state {
    } else {
      Issue.record("expected idle, got \(model.state)")
    }
  }

  /// A refresh that fails must not blank the page underneath the person reading it.
  @Test("A failed refresh keeps the value already loaded")
  func failedRefreshKeepsValue() async {
    let shouldFail = Flag(false)
    let model = ScreenModel<[String]> {
      if shouldFail.isSet { throw Refused() }
      return ["kept"]
    }

    await model.reload()
    #expect(model.state.value == ["kept"])

    shouldFail.isSet = true
    await model.reload()

    #expect(model.state.value == ["kept"], "the loaded value must survive a failed refresh")
    #expect(model.problem == "The server refused to answer.")
  }

  @Test("A refresh that succeeds clears the failure of the one before")
  func refreshFailureClearsOnSuccess() async {
    // The failure lives exactly as long as the value is stale. Kept in the action error,
    // which only an action clears, a page with no actions (Home's sections) reported one
    // failed refresh for the life of the window.
    let shouldFail = Flag(false)
    let model = ScreenModel<[String]> {
      if shouldFail.isSet { throw Refused() }
      return ["kept"]
    }

    await model.reload()
    shouldFail.isSet = true
    await model.reload()
    #expect(model.problem == "The server refused to answer.")

    shouldFail.isSet = false
    await model.reload()
    #expect(model.problem == nil, "a refresh that succeeded left the previous failure up")
    #expect(model.state.value == ["kept"])
  }

  @Test("A canceled refresh is not a failure")
  func canceledRefreshIsNotAFailure() async {
    // `reloads` is a `.task(id:)`: a key that moves cancels the read in flight and starts
    // another. The canceled one has nothing to report; recorded, it put
    // "CancellationError()" under a section header, and nothing cleared it.
    let shouldCancel = Flag(false)
    let model = ScreenModel<[String]> {
      if shouldCancel.isSet { throw CancellationError() }
      return ["kept"]
    }

    await model.reload()
    shouldCancel.isSet = true
    await model.reload()
    #expect(model.problem == nil, "a canceled refresh was reported as a failure")
    #expect(model.state.value == ["kept"])

    // And before there is a value: the state stays as it was, for the read that replaces
    // this one to settle, rather than dropping to a failure nobody caused.
    let fresh = ScreenModel<[String]> { throw CancellationError() }
    await fresh.reload()
    #expect(fresh.problem == nil)
    #expect(fresh.state.isLoading)
  }

  // MARK: - Ordering

  /// A read that does not honor cancellation can finish after the read that replaced it.
  /// Its result is older, so it must be dropped rather than written over the newer one.
  @Test("A read that finishes after a newer one does not overwrite it")
  func supersededReadIsDropped() async {
    let (started, didStart) = AsyncStream<Void>.makeStream()
    let (release, releaseFirst) = AsyncStream<Void>.makeStream()
    let counter = Counter()
    let model = ScreenModel<[String]> {
      counter.reads += 1
      guard counter.reads == 1 else { return ["new"] }
      didStart.yield()
      for await _ in release { break }
      return ["old"]
    }

    let first = Task { await model.reload() }
    for await _ in started { break }
    await model.reload()
    #expect(model.state.value == ["new"])

    releaseFirst.yield()
    await first.value

    #expect(model.state.value == ["new"], "the older read landed over the newer one")
    #expect(model.problem == nil)
  }

  /// The same race against a stopped server: a read in flight when the screen is cleared
  /// must not put the value back.
  @Test("A read in flight when the screen is cleared does not refill it")
  func readAfterClearIsDropped() async {
    let (started, didStart) = AsyncStream<Void>.makeStream()
    let (release, releaseRead) = AsyncStream<Void>.makeStream()
    let model = ScreenModel<[String]> {
      didStart.yield()
      for await _ in release { break }
      return ["stale"]
    }

    let read = Task { await model.reload() }
    for await _ in started { break }
    model.clear()
    releaseRead.yield()
    await read.value

    #expect(model.state.value == nil)
  }

  /// The busy flag is a count, as `ActionRunner`'s is: the first of two overlapping actions
  /// to finish must not re-enable buttons beside the one still running.
  @Test("Overlapping actions keep the busy flag up until the last one ends")
  func overlappingActionsKeepBusy() async {
    let (started, didStart) = AsyncStream<Void>.makeStream()
    let (release, releaseFirst) = AsyncStream<Void>.makeStream()
    let model = ScreenModel<[String]> { [] }
    await model.reload()

    let first = Task {
      await model.perform {
        didStart.yield()
        for await _ in release { break }
      }
    }
    for await _ in started { break }
    #expect(model.isPerforming)

    await model.perform {}
    #expect(model.isPerforming, "the second action to start cleared the first one's flag")

    releaseFirst.yield()
    await first.value
    #expect(!model.isPerforming)
  }

  // MARK: - Actions

  @Test("An action re-reads on success")
  func actionRefreshes() async {
    let stored = Store(["one"])
    let model = ScreenModel<[String]> { stored.values }
    await model.reload()

    await model.perform { stored.values.append("two") }

    #expect(model.state.value == ["one", "two"])
    #expect(model.problem == nil)
  }

  /// An action failing is a message beside a list that is still perfectly valid, not a
  /// reason to replace the list with an error page.
  @Test("A failed action reports without discarding the list")
  func actionFailureKeepsList() async {
    let model = ScreenModel<[String]> { ["still here"] }
    await model.reload()

    await model.perform { throw Refused() }

    #expect(model.state.value == ["still here"])
    #expect(model.problem == "The server refused to answer.")
  }

  /// The action may have partly applied before it threw, so the page must not show state
  /// from before it ran.
  @Test("A failed action still re-reads")
  func failedActionStillRefreshes() async {
    let stored = Store(["before"])
    let model = ScreenModel<[String]> { stored.values }
    await model.reload()

    await model.perform {
      stored.values = ["after"]
      throw Refused()
    }

    #expect(model.state.value == ["after"])
    #expect(model.problem != nil)
  }

  /// For the handful of actions with one overwhelmingly likely cause the error does not
  /// name: a contacts re-index failing on a missing permission.
  @Test("A supplied failure message replaces the error's own")
  func failureMessageOverride() async {
    let model = ScreenModel<[String]> { [] }
    await model.reload()

    await model.perform(failureMessage: "check Contacts permission") { throw Refused() }

    #expect(model.problem == "check Contacts permission")
  }

  @Test("A succeeding action clears the previous failure")
  func successClearsPreviousFailure() async {
    let model = ScreenModel<[String]> { [] }
    await model.reload()

    await model.perform { throw Refused() }
    #expect(model.problem != nil)

    await model.perform {}
    #expect(model.problem == nil)
  }

  // MARK: - What the screens read

  /// `problem` is what an empty-state branch has to consult before deciding it is empty:
  /// a failed read has no value, so `value ?? []` is empty, and a page keyed off the count
  /// alone renders "nothing here yet" over an error.
  @Test("An action failure takes precedence over a read failure")
  func actionFailureWins() async {
    let shouldFail = Flag(true)
    let model = ScreenModel<[String]> {
      if shouldFail.isSet { throw Refused() }
      return []
    }
    await model.reload()
    #expect(model.problem == "The server refused to answer.")

    shouldFail.isSet = false
    await model.perform(failureMessage: "the action's own message") { throw Unlabeled() }

    #expect(model.problem == "the action's own message")
  }

  /// A refresh keeps the value on screen, so the state alone cannot say a read is running.
  /// Check Again on the Tailscale card disables on this.
  @Test("A refresh over a value is reading, while the state stays loaded")
  func refreshIsReading() async throws {
    let (held, release) = AsyncStream<Void>.makeStream()
    let reads = ReadCount()
    let model = ScreenModel<Int> {
      reads.value += 1
      // The first read answers at once; the refresh waits to be released.
      if reads.value > 1 { for await _ in held { break } }
      return 7
    }
    await model.reload()
    #expect(!model.isReading)

    let refresh = Task { @MainActor in await model.reload() }
    try await waitUntil("the refresh to start") { model.isReading }
    #expect(model.state.value == 7, "the value stays on screen while it refreshes")
    release.yield()
    await refresh.value
    #expect(!model.isReading)
  }
}

/// How many times a screen has read, from inside the read.
@MainActor
private final class ReadCount {
  var value = 0
}
