//  MessageSearchStatus
//  What the message search index is, as the Message Search section says it.
//
//  Off the view, for two reasons. It was a type nested in `MessageSearchSection`, the second
//  of the shapes that hide a decision from a test, and the rule that decides when the section
//  says "not running" instead of reading the index was a `switch` inside a `private func`,
//  the first. Both are here so `MessageSearchStatusModelTests` can state them.
//
//  Derived from the store rather than mirrored from the service, so there is no second copy
//  of the truth to go stale. The one exception is the service not running, which the followed
//  health says and the file cannot; see `blockedByService(_:enabled:)`.

import BBServiceKit

package enum MessageSearchStatus: Equatable, Sendable {
  /// SQLite here is too old. Nothing to do about it, so the row explains instead of
  /// offering an action.
  case unsupported(reason: String)
  case building(indexed: Int)
  case ready(indexed: Int)
  /// The store would not answer. Its own state rather than a count of zero: "0 messages
  /// so far" over a read that failed reads as an index that has not started.
  case unreadable(String)
  /// Switched on and the service is not running, so there is no index to report on. The
  /// words are `ServiceStatusSummary`'s, drawn from the followed health.
  case notRunning

  /// Whether the indexer's health means there is no index to read, so the section says the
  /// service is not running rather than reading a store that is not open.
  ///
  /// Reading one would say "The index could not be read" beside a switch that is on, when
  /// the truth is a missing permission. Waiting on a permission or a person is not running
  /// either; waiting for its turn at startup is transient, and drawing "not running" for it
  /// would flash on every start. With the switch off nothing is drawn below it at all.
  package static func blockedByService(_ health: ServiceHealth?, enabled: Bool) -> Bool {
    guard enabled else { return false }
    switch health {
    case .inactive, .failed, .waiting(_, .permission), .waiting(_, .person): return true
    case .stopped, .starting, .running, .degraded, .waiting(_, .queued), nil: return false
    }
  }

  /// The status a count read describes: complete, or a backfill still walking the table.
  package static func counted(_ indexed: Int, complete: Bool) -> MessageSearchStatus {
    complete ? .ready(indexed: indexed) : .building(indexed: indexed)
  }
}
