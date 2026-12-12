//  CapabilityConditions
//  The facts every answer about a capability is decided from, as one value.
//
//  Two readers ask whether a capability can be used here: `GET /api/v2/server/capabilities`
//  (`CapabilityReport`) and the app's features cards (`listing(_:privateAPIConnected:tier:)`).
//  Both build this value and ask `assess(_:license:)` or `assess(_:tier:)`, which call
//  `PrivateAPICapability.assess`, so there is one rule. A reader deciding from the version
//  table alone disagrees with the route on a Mac whose Messages lacks a selector the table
//  promises: the API says `not_resolved_by_helper` and that reader draws a checkmark.
//
//  The tier half takes either form because the two readers hold different things: the route
//  has the license status itself, the card only the tier the subscription page reported.
//  `subscriptionRefusal(holding:)` is refused exactly when `LicenseStatus.refusal(forRequired:)`
//  is for the status that tier came from, and `CapabilityAssessmentTests` holds the two to
//  that across every status.

import BBLicenseModel
import BBPrivateAPIContract
import Foundation

package struct CapabilityConditions: Sendable, Equatable {
  /// The macOS major version the answer is for.
  package let macOSMajor: Int
  /// The helpers registered with the server.
  package let connectedHelpers: Set<HelperHost>
  /// What the Messages helper reported resolving when it registered, or nil when it has not.
  /// Only true of the running Mac: a caller asking about another release passes nil.
  package let helperReport: HelperCapabilityReport?

  package init(
    macOSMajor: Int, connectedHelpers: Set<HelperHost>, helperReport: HelperCapabilityReport?
  ) {
    self.macOSMajor = macOSMajor
    self.connectedHelpers = connectedHelpers
    self.helperReport = helperReport
  }

  /// A prediction from the version table alone: every helper connected or none, and no report.
  /// What the card drew before a report existed, and what a test of the layout asks for.
  package static func versionTable(macOSMajor: Int, privateAPIConnected: Bool) -> Self {
    CapabilityConditions(
      macOSMajor: macOSMajor,
      connectedHelpers: privateAPIConnected ? Set(HelperHost.allCases) : [],
      helperReport: nil)
  }

  /// What the Messages helper reported for `capability`, or nil when it did not report on it:
  /// the same lookup as `MessagesDoor.reported(_:)`.
  package func reported(_ capability: PrivateAPICapability) -> Bool? {
    capability.helperFact.flatMap { helperReport?[$0] }
  }

  /// Whether this Mac's Messages has what `capability` uses: the helper's report where it made
  /// one, the version table otherwise.
  package func runsHere(_ capability: PrivateAPICapability) -> Bool {
    capability.isAvailable(onMajorVersion: macOSMajor, reported: reported(capability))
  }

  /// Everything that stands between `capability` and being used, for a holder of the license.
  package func assess(_ capability: PrivateAPICapability, license: LicenseStatus)
    -> CapabilityAssessment
  {
    capability.assess(
      onMajorVersion: macOSMajor, reported: reported(capability),
      helperConnected: connectedHelpers.contains(capability.helperHost), license: license)
  }

  /// The same answer for a holder of `tier`, or of no subscription when it is nil.
  package func assess(_ capability: PrivateAPICapability, tier: SubscriptionTier?)
    -> CapabilityAssessment
  {
    capability.assess(
      onMajorVersion: macOSMajor, reported: reported(capability),
      helperConnected: connectedHelpers.contains(capability.helperHost),
      subscriptionRefusal: capability.subscriptionRefusal(holding: tier))
  }
}
