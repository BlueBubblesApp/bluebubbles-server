//  MCPReadBudget
//  How many messages one token may be handed in a rolling hour.
//
//  Every list tool pages, so without a ceiling "read the whole database" is a loop that
//  finishes. The budget turns it into something that stops after a thousand messages and
//  shows up in the audit log as a refusal, which an operator would notice.
//
//  **Reserve, then settle.** A tool reserves the page it is about to read and hands back
//  what the page did not use. Checking the remainder first and charging afterwards would let
//  two calls on one token each see the same remainder and both spend it.
//
//  Time is an injected `BBClock`, read when the budget is asked, so there is no timer to own
//  and a test moves the hour by hand. State is per token and is dropped once a token's hour
//  has emptied, so a revoked token leaves nothing behind.

import BBCore
import Foundation

package actor MCPReadBudget {

  /// The design's ceiling: a thousand messages per token per rolling hour.
  package static let standardLimit = 1_000
  package static let window: TimeInterval = 3_600

  package nonisolated let limit: Int
  private let clock: any BBClock
  private var spent: [String: [(at: Date, count: Int)]] = [:]

  package init(limit: Int = MCPReadBudget.standardLimit, clock: any BBClock = SystemClock()) {
    self.limit = max(0, limit)
    self.clock = clock
  }

  /// How many messages `clientID` may still be handed in the current window.
  package func remaining(for clientID: String) -> Int {
    prune(clientID)
    let used = spent[clientID, default: []].reduce(0) { $0 + $1.count }
    return max(0, limit - used)
  }

  /// Takes up to `count` from the client's budget and returns how many it got.
  ///
  /// Zero means the budget is spent. The caller reads no more than it was granted and gives
  /// back the difference with `refund`.
  package func reserve(_ count: Int, for clientID: String) -> Int {
    let granted = min(max(0, count), remaining(for: clientID))
    if granted > 0 { spent[clientID, default: []].append((clock.now, granted)) }
    return granted
  }

  /// Returns what a reservation did not use, taken from the client's newest entries.
  package func refund(_ count: Int, for clientID: String) {
    var owed = max(0, count)
    guard owed > 0, var entries = spent[clientID] else { return }
    while owed > 0, let last = entries.popLast() {
      if last.count > owed {
        entries.append((last.at, last.count - owed))
        owed = 0
      } else {
        owed -= last.count
      }
    }
    spent[clientID] = entries.isEmpty ? nil : entries
  }

  private func prune(_ clientID: String) {
    guard let entries = spent[clientID] else { return }
    let horizon = clock.now.addingTimeInterval(-Self.window)
    let live = entries.filter { $0.at > horizon }
    spent[clientID] = live.isEmpty ? nil : live
  }
}
