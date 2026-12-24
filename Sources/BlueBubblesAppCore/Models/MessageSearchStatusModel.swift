//  MessageSearchStatusModel
//  What the Message Search section reads, and its one action, off the view.
//
//  A read is three questions asked in order, and the order is the rule: is the switch on (a
//  setting), is the indexer running at all (the followed health, which the file cannot say),
//  and only then what the index holds (its availability, whether the backfill is finished, how
//  much is in it). Rebuild is a flag the indexer acts on, then the same read again. That
//  sequence sat on `MessageSearchSection` as two `private func`s with a hand-written busy
//  flag beside the status; here `MessageSearchStatusModelTests` drives it against a scripted
//  index, and Rebuild's busy flag and failure are an `ActionRunner`.
//
//  IT READS THE STORE, NOT THE SERVICE, for the reason the section's header gives. The doors
//  are handed over so a test supplies them: the switch, the indexer's followed health, and the
//  store (nil with no server).

import BBCore
import BBIMessage
import BBServiceKit
import Observation

/// What the Message Search section asks of the index store.
package protocol MessageSearchIndex: Sendable {
  var lastAvailability: SearchIndexStore.Availability { get async }
  func isBackfillComplete() async throws -> Bool
  func indexedCount() async throws -> Int
  func requestRebuild() async throws
}

extension SearchIndexStore: MessageSearchIndex {}

@MainActor
@Observable
package final class MessageSearchStatusModel {

  package struct Doors {
    /// Whether the index is switched on. Throws `ServerNotRunning` with no server.
    package let isEnabled: @MainActor () async throws -> Bool
    /// The indexer's followed health, nil before it has reported.
    package let health: @MainActor () -> ServiceHealth?
    /// The index store, nil with no server.
    package let index: @MainActor () -> (any MessageSearchIndex)?

    package init(
      isEnabled: @escaping @MainActor () async throws -> Bool,
      health: @escaping @MainActor () -> ServiceHealth?,
      index: @escaping @MainActor () -> (any MessageSearchIndex)?
    ) {
      self.isEnabled = isEnabled
      self.health = health
      self.index = index
    }
  }

  private let doors: Doors

  /// Rebuild's busy flag and what it said when it was refused, run as the operator.
  package let runner = ActionRunner()

  /// Nil until the setting has been read, so the status card does not flash in and out on a
  /// server that has it off.
  package private(set) var isEnabled: Bool?
  /// Nil while it is being read, and with the switch off or no server.
  package private(set) var status: MessageSearchStatus?

  package init(doors: Doors) {
    self.doors = doors
  }

  /// Reads the switch, then the indexer's health, then the store.
  package func refresh() async {
    let enabled: Bool
    do {
      enabled = try await doors.isEnabled()
    } catch {
      // `ServerNotRunning`: there is no index to report on, and the settings page around
      // this section is already showing the stopped notice in its place.
      isEnabled = nil
      status = nil
      return
    }
    isEnabled = enabled
    if MessageSearchStatus.blockedByService(doors.health(), enabled: enabled) {
      status = .notRunning
      return
    }
    guard enabled, let index = doors.index() else {
      status = nil
      return
    }
    if case .unsupported(let reason) = await index.lastAvailability {
      status = .unsupported(reason: reason)
      return
    }
    // A read that fails says so. A `try?` to false and zero would draw a healthy-looking
    // "0 messages so far" over a store that will not answer.
    do {
      let complete = try await index.isBackfillComplete()
      let count = try await index.indexedCount()
      status = MessageSearchStatus.counted(count, complete: complete)
    } catch {
      status = .unreadable(DiagnosticText.sentence(for: error))
    }
  }

  /// Asks the indexer to walk the table again, then reads what it now says.
  ///
  /// A FLAG, not a restart. The indexer notices on its next pass; see
  /// `SearchIndexStore.requestRebuild`. A request that could not be made is the runner's
  /// failure, said under the button: a `try?` would leave the button doing nothing visible.
  package func rebuild() async {
    let index = doors.index()
    await runner.perform {
      try await index.orServerNotRunning().requestRebuild()
      return nil
    }
    guard !(runner.outcome?.isFailure ?? false) else { return }
    await refresh()
  }
}
