//  AlertRowSummaryTests
//  What the alert card says about when and how often.

import BBCore
import BBDiagnostics
import BlueBubblesAppCore
import Foundation
import Testing

@Suite("Alert row summary")
struct AlertRowSummaryTests {

  @Test("One alert says its age, and a repeated one says how many times")
  func when() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    var alert = UserAlert(
      severity: .info, title: "Title", body: "Body", source: .integrations,
      createdAt: now.addingTimeInterval(-600))
    let once = AlertRowSummary.when(alert, now: now)
    #expect(once == HomeDashboard.relative(alert.lastOccurredAt, to: now))
    alert.occurrenceCount = 3
    #expect(AlertRowSummary.when(alert, now: now) == "\(once) · 3 times")
  }

  @Test("A card is spoken with its severity, which it otherwise shows only as a symbol")
  func spoken() {
    let labels = Severity.allCases.map { severity in
      AlertRowSummary.spoken(
        UserAlert(severity: severity, title: "Title", body: "Body", source: .integrations))
    }
    #expect(Set(labels).count == Severity.allCases.count, "two severities sound the same")
    #expect(labels.allSatisfy { $0.hasPrefix("Unread alert, ") })
    var read = UserAlert(severity: .error, title: "Title", body: "Body", source: .integrations)
    read.readAt = Date(timeIntervalSince1970: 0)
    #expect(AlertRowSummary.spoken(read) == "Alert, error")
  }
}
