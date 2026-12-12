//  CapabilityAssessment
//  Whether one capability can be used on this server right now, every reason it cannot, and
//  where the macOS half of the answer came from.
//
//  The features card asks one question per row and draws one answer: this assessment's first
//  reason (`FeatureAvailability.init(_:of:)`), from the same `CapabilityConditions` the route
//  builds, so the card and a client are told the same first thing. A client asks a different
//  question: "if I offer this, will the route serve it?", and the honest
//  answer to that can be several things at once. A poll on macOS 15 with no helper and no
//  subscription needs all three, and reporting only the first would have a client set up the
//  Private API and then meet a 402. So this lists EVERY unmet requirement, in the order the
//  card resolves them, and the first is the one to show.
//
//  The order is the one the card draws, and `CapabilityAssessmentTests` holds the card to it:
//  macOS first, because nothing else fixes it; then the helper; then the tier, because a
//  subscription for something that still would not run is the worst thing to offer.
//
//  Each half is read from the place a gate reads it, so this cannot disagree with a route:
//  the macOS half is `isAvailable(onMajorVersion:reported:)`, which every version gate calls
//  with the helper's report before the version table; the tier half is
//  `LicenseStatus.refusal(forRequired:)`, the license stage's one decision. What this adds is
//  WHICH helper a capability runs in, read off the actions it declares, because the FaceTime
//  helper comes and goes on its own.

import BBLicenseModel
import BBPrivateAPIContract
import Foundation

/// What stands between one capability and being used here, and how that was decided.
package struct CapabilityAssessment: Sendable, Equatable {

  /// One unmet requirement. Raw values are wire values: a client branches on them.
  package enum Reason: String, Sendable, Hashable, CaseIterable {
    /// No helper has said otherwise, and this macOS predates `minimumMacOS`.
    case needsNewerMacOS = "needs_newer_macos"
    /// The running Messages helper checked the capability's evidence and did not find it,
    /// whatever the version table predicts: a selector Apple removed within a release.
    case notResolvedByHelper = "not_resolved_by_helper"
    /// The helper the capability runs in is not connected.
    case needsPrivateAPI = "needs_private_api"
    /// Its routes need a tier this server's license does not grant.
    case needsSubscription = "needs_subscription"

    /// What the reason tells a client, for the reasons table in `docs/api/README.md`, which
    /// is generated from these cases in their declared order: the order to resolve them.
    package var meaning: String {
      switch self {
      case .needsNewerMacOS:
        "This macOS predates the capability's `minimum_macos`, and no helper has said otherwise"
      case .notResolvedByHelper:
        "The running Messages helper checked the capability's evidence and did not find it, "
          + "whatever the release number predicts"
      case .needsPrivateAPI: "The helper named by `helper` is not connected"
      case .needsSubscription:
        "Its routes need a tier this server's license does not grant; `subscription_refusal` "
          + "is the reason a 402 would carry"
      }
    }
  }

  /// Where the macOS half of the answer came from.
  package enum Source: String, Sendable, Hashable, CaseIterable {
    /// The Messages helper's registration report: a measurement of the running Messages.
    case helperReport = "helper_report"
    /// `minimumMacOS` against the running release: a prediction, used when no helper has
    /// reported on this capability (none is connected, or it is not one the helper checks).
    case versionTable = "version_table"
  }

  /// Every unmet requirement, in the order to resolve them. Empty when it is available.
  package let reasons: [Reason]
  package let source: Source
  /// The 402 a gated route would answer with, when `reasons` holds `needsSubscription`.
  package let subscriptionRefusal: LicenseRefusal?

  package init(reasons: [Reason], source: Source, subscriptionRefusal: LicenseRefusal?) {
    self.reasons = reasons
    self.source = source
    self.subscriptionRefusal = subscriptionRefusal
  }

  package var isAvailable: Bool { reasons.isEmpty }
}

extension PrivateAPICapability {

  /// The helper this capability's actions run in.
  ///
  /// Read off the actions it declares, so it cannot be declared wrongly beside them: a
  /// capability naming FaceTime actions runs in FaceTime's helper, and everything else in
  /// Messages'. `CapabilityAssessmentTests` refuses a capability naming both.
  package var helperHost: HelperHost { faceTimeActions.isEmpty ? .messages : .faceTime }

  /// Everything that stands between this capability and being used here.
  ///
  /// - Parameters:
  ///   - majorVersion: the running macOS major version.
  ///   - reported: what the Messages helper reported for this capability, or nil when it has
  ///     not (`MessagesDoor.reported(_:)`, the value every gate reads).
  ///   - helperConnected: whether `helperHost`'s helper is registered.
  ///   - license: this server's license status.
  package func assess(
    onMajorVersion majorVersion: Int, reported: Bool?, helperConnected: Bool,
    license: LicenseStatus
  ) -> CapabilityAssessment {
    assess(
      onMajorVersion: majorVersion, reported: reported, helperConnected: helperConnected,
      subscriptionRefusal: license.refusal(forRequired: minimumTier))
  }

  /// The same decision with the tier half already answered: the 402 a gated route would give,
  /// or nil when it would give none. `assess(onMajorVersion:reported:helperConnected:license:)`
  /// passes `LicenseStatus.refusal(forRequired:)`; the features card, which holds only a tier,
  /// passes `subscriptionRefusal(holding:)`.
  package func assess(
    onMajorVersion majorVersion: Int, reported: Bool?, helperConnected: Bool,
    subscriptionRefusal refusal: LicenseRefusal?
  ) -> CapabilityAssessment {
    var reasons: [CapabilityAssessment.Reason] = []
    if !isAvailable(onMajorVersion: majorVersion, reported: reported) {
      reasons.append(reported == false ? .notResolvedByHelper : .needsNewerMacOS)
    }
    if !helperConnected { reasons.append(.needsPrivateAPI) }
    if refusal != nil { reasons.append(.needsSubscription) }
    return CapabilityAssessment(
      reasons: reasons, source: reported == nil ? .versionTable : .helperReport,
      subscriptionRefusal: refusal)
  }

  /// The refusal a holder of `tier` meets, or of no subscription when it is nil.
  ///
  /// What `LicenseStatus.refusal(forRequired:)` answers for a status whose tier this is: a
  /// status with no token has no tier and is refused, and a token is refused only below the
  /// floor. `CapabilityAssessmentTests` holds the two together for every status.
  package func subscriptionRefusal(holding tier: SubscriptionTier?) -> LicenseRefusal? {
    guard let floor = minimumTier else { return nil }
    guard let tier else { return .noLicense }
    return tier.satisfies(floor) ? nil : .insufficientTier(required: floor, held: tier)
  }
}

extension PrivateAPICapability.Category {

  /// Stable and wire-safe, unlike `rawValue`, which is the heading a person reads and may be
  /// reworded.
  package var id: String {
    switch self {
    case .messages: "messages"
    case .reactions: "reactions"
    case .organizing: "organizing"
    case .faceTime: "facetime"
    case .findMy: "find-my"
    }
  }
}
