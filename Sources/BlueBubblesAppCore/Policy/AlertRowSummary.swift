//  AlertRowSummary
//  The words on an alert card that are not the alert's own.

import BBCore
import BBDiagnostics
import Foundation

package enum AlertRowSummary {

  /// When it last happened, and how often when it was more than once. Repeats are one row
  /// saying "47 times", not 47 rows, so a flapping proxy does not bury everything else.
  package static func when(_ alert: UserAlert, now: Date) -> String {
    let age = HomeDashboard.relative(alert.lastOccurredAt, to: now)
    guard alert.occurrenceCount > 1 else { return age }
    return "\(age) · \(alert.occurrenceCount.counted("time"))"
  }

  /// What the card is called out loud: whether it has been read, and how serious it is, which
  /// the card otherwise shows only as a dot and a symbol.
  package static func spoken(_ alert: UserAlert) -> String {
    let severity =
      switch alert.severity {
      case .info: "information"
      case .success: "success"
      case .warning: "warning"
      case .error: "error"
      case .critical: "critical"
      }
    return "\(alert.readAt == nil ? "Unread alert" : "Alert"), \(severity)"
  }
}
