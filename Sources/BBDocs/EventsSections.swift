//  EventsSections
//  `docs/EVENTS.md`'s suppression table, from `FirebaseProvider.suppressed`.
//
//  The rows are the events Firebase declines and the reason each is declined, read from the
//  declaration; the Firebase column is what `FirebaseProvider.referenceSubscription` answers
//  for the event. The other three columns are "yes" by construction rather than by a
//  subscription to read: the socket sink takes every event the bus offers, and an ntfy topic
//  or a webhook declines only what its own configured list leaves out.

import BBEvents
import BBPushKit
import Foundation

enum EventsSections {

  static let sections = [
    GeneratedSection("firebase-suppression") { _ in suppression() }
  ]

  static func suppression() -> String {
    var table = MarkdownTable("Event", "Socket", "Firebase", "ntfy", "Webhooks", "Why")
    func firebase(_ event: EventName) -> String {
      FirebaseProvider.referenceSubscription.includes(event) ? "yes" : "**no**"
    }
    let suppressed = Set(FirebaseProvider.suppressed.map(\.event))
    for entry in FirebaseProvider.suppressed {
      table.append(
        code(entry.event.rawValue), "yes", firebase(entry.event), "yes", "yes", entry.reason)
    }
    // Any event Firebase is not told to decline answers for "everything else".
    if let other = EventName.webhookSubscribable.first(where: { !suppressed.contains($0) }) {
      table.append("everything else", "yes", firebase(other), "yes", "yes", "")
    }
    return table.rendered
  }
}
