//  AuditRetention
//  How long records are kept, and when the sweep runs.
//
//  A number of days, where zero means forever. Forever is a real policy rather than an
//  oversight: a site that forwards every record to a SIEM may want the local copy bounded,
//  and a site with no SIEM may be keeping the local copy BECAUSE it is the record, so the
//  choice is the operator's. The default is ninety days, which holds a quarter's worth on a
//  busy server without the table becoming the largest thing in `app.db`.
//
//  The sweep runs when the audit log starts and once a day after that. A record is kept for
//  at least its full retention: the cutoff is computed from the day count exactly, and the
//  sweep can only ever run late.

import Foundation

package struct AuditRetentionPolicy: Sendable, Hashable {

  package static let defaultDays = 90
  /// Ten years. A number field needs a ceiling, and beyond this "forever" is the honest
  /// answer.
  package static let maximumDays = 3650
  /// Daily. The window is measured in days, so anything finer buys nothing.
  package static let sweepInterval: Duration = .seconds(24 * 60 * 60)

  /// Days to keep a record. Zero keeps every record.
  package let days: Int

  package init(days: Int) {
    self.days = min(max(days, 0), Self.maximumDays)
  }

  package static let `default` = AuditRetentionPolicy(days: defaultDays)

  /// The policy a stored field value names. Empty or unreadable is the default, so an install
  /// that never touched the field keeps ninety days rather than nothing or everything.
  package static func parse(_ stored: String?) -> AuditRetentionPolicy {
    AuditRetentionPolicy(
      storedDays: stored.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) })
  }

  /// The policy a field already read as a number names: nil is the default.
  package init(storedDays days: Int?) {
    self = days.map(AuditRetentionPolicy.init(days:)) ?? .default
  }

  package var keepsForever: Bool { days == 0 }

  /// Records that occurred before this are removed. Nil when nothing is ever removed.
  package func cutoff(now: Date) -> Date? {
    guard !keepsForever else { return nil }
    return now.addingTimeInterval(-Double(days) * 24 * 60 * 60)
  }

  /// One line for a settings row or a summary.
  package var summary: String {
    keepsForever ? "kept forever" : "kept for \(days) days"
  }
}
