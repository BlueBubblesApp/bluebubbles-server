//  AlertCenterReporter
//  How a module below the composition root tells the user something, without deciding how
//  the alert is filed.
//
//  The Private API runtime and push each have things a person must hear about. They are
//  handed this reporter's `raise` by the composition root and say a title and a sentence: the
//  source and the dedupe key are the two things a module could not know from inside itself
//  (where the alert is filed, and whether a repeat should coalesce), so they are decided where
//  the reporter is built. One struct rather than a bridge type per module, and no protocol of
//  its own: a module takes the function, a test passes its own, and the reporter raises
//  through `AlertRaising`.

import BBCore

package struct AlertCenterReporter: Sendable {

  private let center: any AlertRaising
  private let source: Subsystem
  private let severity: Severity
  /// Nil raises a fresh alert each time. A fixed key coalesces repeats into one row with an
  /// occurrence count: right for a retry loop, wrong for a sequence of distinct events.
  private let dedupeKey: AlertKey?

  package init(
    center: any AlertRaising, source: Subsystem, severity: Severity = .error,
    dedupeKey: AlertKey? = nil
  ) {
    self.center = center
    self.source = source
    self.severity = severity
    self.dedupeKey = dedupeKey
  }

  package func raise(title: String, detail: String) async {
    await center.raise(
      UserAlert(
        severity: severity, title: title, body: detail, source: source, dedupeKey: dedupeKey
      )
    )
  }
}
