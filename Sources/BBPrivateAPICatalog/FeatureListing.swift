//  FeatureListing
//  The order and grouping the features screen draws, as data.
//
//  Off the view for the reason `SettingsTabs` and `WebhookEventCatalog` are, which is NOT that
//  the app cannot be tested: `BlueBubblesAppTests` depends on the executable target and runs
//  fine. The reason is that a decision embedded in a `body` can only be asserted by rendering
//  one, and a list's order, grouping and cut-off are facts about the list rather than about
//  how it is drawn. Here they are values a test reads directly.
//
//  So what is here is every decision worth getting wrong: which groups appear, in what order,
//  what each heading says, and where a collapsed list is cut. The view maps these to rows and
//  owns nothing but symbols and spacing.
//
//  WHAT EACH ROW SAYS IS NOT DECIDED HERE. A row's answer is the first reason
//  `PrivateAPICapability.assess` gives for the same `CapabilityConditions`, which is what
//  `GET /api/v2/server/capabilities` reports, so the card and a client are told the same
//  thing: the running helper's report before the version table, then whether the helper the
//  capability runs in is connected, then the tier. This file decides only where the row goes.
//
//  The cut is the subtle one. It counts FEATURES, not entries, so headings do not eat the
//  budget; and it never ends on a heading, because a list that stops immediately after
//  "Also needs a newer macOS" promises a group and then shows none of it.

import BBLicenseModel
import Foundation

/// Why a feature is or is not available, which is what decides how a row is drawn.
package enum FeatureAvailability: Sendable, Hashable {
  case available
  /// Present on this macOS, but the helper it runs in is not connected.
  case needsPrivateAPI
  /// Would need a macOS upgrade, whatever else is true.
  case needsNewerMacOS
  /// The running Messages helper looked for what this feature uses and did not find it,
  /// whatever the version table predicts for this release: Apple removed or renamed it.
  case missingFromMessages
  /// Present on this macOS and reachable, but its routes are part of a paid tier this server
  /// does not hold.
  ///
  /// A SEPARATE AXIS from the ones above, and the order they are resolved in is the design: a
  /// capability macOS does not have, or the helper cannot reach, is not something a
  /// subscription fixes, so those answers come first. Offering to sell someone a feature
  /// their Mac cannot run would be the worst version of this screen.
  case needsSubscription(SubscriptionTier)

  /// The row for an assessment: its first reason, the one to resolve first.
  package init(_ assessment: CapabilityAssessment, of capability: PrivateAPICapability) {
    switch assessment.reasons.first {
    case nil: self = .available
    case .needsNewerMacOS: self = .needsNewerMacOS
    case .notResolvedByHelper: self = .missingFromMessages
    case .needsPrivateAPI: self = .needsPrivateAPI
    // A refusal needs a floor, so a capability with none never reaches this case.
    case .needsSubscription:
      self = capability.minimumTier.map { .needsSubscription($0) } ?? .available
    }
  }
}

/// One line of the features card.
package enum FeatureListEntry: Sendable, Identifiable, Hashable {
  /// A group heading. `isProminent` marks the ones that are a call to action rather than a
  /// category: those get a symbol and full-strength text.
  case heading(String, isProminent: Bool)
  case feature(PrivateAPICapability, FeatureAvailability)
  /// A rule between two blocks. Here rather than in the view because where one block ends
  /// and another begins is a fact about the list, not a decision about spacing.
  case separator
  /// A line explaining the block that follows.
  case note(String)

  package var id: String {
    switch self {
    case .heading(let text, _): "heading:\(text)"
    case .feature(let capability, _): "feature:\(capability.id)"
    case .separator: "separator"
    case .note(let text): "note:\(text)"
    }
  }

  package var isFeature: Bool {
    if case .feature = self { return true }
    return false
  }

  /// The row's answer, when this is a row.
  package var availability: FeatureAvailability? {
    if case .feature(_, let availability) = self { return availability }
    return nil
  }
}

extension PrivateAPICapability {

  /// The heading over what the running Messages lacks. A category heading, not a call to
  /// action: nothing on this Mac fixes it.
  package static let missingHeading = "Missing from this Mac's Messages"

  /// The categories present in a set, in declaration order.
  package static func grouped(
    _ capabilities: [PrivateAPICapability]
  ) -> [(category: Category, capabilities: [PrivateAPICapability])] {
    Category.allCases.compactMap { category in
      let members = capabilities.filter { $0.category == category }
      return members.isEmpty ? nil : (category, members)
    }
  }

  /// The whole card, in order, from the version table alone.
  ///
  /// `listing(_:privateAPIConnected:tier:)` with no helper report and every helper connected
  /// or none. Kept for the layout's tests, which are about the table.
  package static func listing(
    macOSMajor: Int, privateAPIConnected: Bool, tier: SubscriptionTier? = nil
  ) -> [FeatureListEntry] {
    listing(
      .versionTable(macOSMajor: macOSMajor, privateAPIConnected: privateAPIConnected),
      privateAPIConnected: privateAPIConnected, tier: tier)
  }

  /// The whole card, in order.
  ///
  /// Two different lists, because the two states answer different questions. Connected, it is
  /// "what can I do": what works, then what an upgrade would add. Not connected, it is "what
  /// am I missing", which is everything, split at this Mac's macOS so the half that also
  /// needs an upgrade is not promised alongside the half that does not.
  ///
  /// What the running Messages helper reported missing is its own group in either state,
  /// under `missingHeading`: it is neither something that works nor something an upgrade is
  /// known to bring. What it reported PRESENT on a release the table puts later is listed with
  /// what works, and offered as no upgrade.
  ///
  /// - Parameters:
  ///   - conditions: what each row is assessed against.
  ///   - privateAPIConnected: which of the two lists to draw, the page's own answer
  ///     (`PrivateAPIPresence.showsAvailableFeatures`), so the card and the status card under
  ///     it agree on which state the page is in.
  ///   - tier: what this server's subscription entitles it to, or `nil` for none.
  package static func listing(
    _ conditions: CapabilityConditions, privateAPIConnected: Bool,
    tier: SubscriptionTier? = nil
  ) -> [FeatureListEntry] {
    let row = { (capability: PrivateAPICapability) in
      FeatureListEntry.feature(
        capability, FeatureAvailability(conditions.assess(capability, tier: tier), of: capability))
    }
    let missing = all.filter { conditions.reported($0) == false }
    let runs = all.filter { conditions.runsHere($0) }
    let later = all.filter { !conditions.runsHere($0) && conditions.reported($0) == nil }
    var entries: [FeatureListEntry] = []

    if !privateAPIConnected {
      entries.append(.heading("Set up the Private API to unlock", isProminent: true))
    }
    for group in grouped(runs) {
      entries.append(.heading(group.category.rawValue, isProminent: false))
      entries += group.capabilities.map(row)
    }

    if !missing.isEmpty {
      entries.append(.separator)
      entries.append(.heading(missingHeading, isProminent: false))
      entries.append(
        .note("The Private API looked for these in the running Messages and did not find them."))
      entries += missing.map(row)
    }

    if privateAPIConnected {
      let upgrades = later.upgradePaths(from: conditions.macOSMajor)
      for (index, upgrade) in upgrades.enumerated() {
        entries.append(.separator)
        // Said once, above the first group, and only when there is more than one; with a
        // single upgrade there is no order to explain. It carries two facts a reader
        // otherwise has to infer: which way the list runs, and that the groups are
        // INCREMENTAL. Without the second half, someone skimming the top group reads it as
        // everything that release offers.
        if index == 0 && upgrades.count > 1 {
          entries.append(
            .note("Newest first. Upgrading to the one at the top includes everything below it."))
        }
        entries.append(
          .heading("Upgrade to \(releaseName(upgrade.macOS)) to add", isProminent: true))
        entries += upgrade.capabilities.map(row)
      }
    } else {
      let alsoNeedsUpgrade = later.unavailable(on: conditions.macOSMajor)
      if !alsoNeedsUpgrade.isEmpty {
        entries.append(.separator)
        entries.append(.heading("Also needs a newer macOS", isProminent: true))
        entries += alsoNeedsUpgrade.map(row)
      }
    }
    return entries
  }

  /// The subscription page's card from the version table alone, for the layout's tests.
  package static func subscriptionListing(
    macOSMajor: Int, privateAPIConnected: Bool, tier: SubscriptionTier?
  ) -> [FeatureListEntry] {
    subscriptionListing(
      .versionTable(macOSMajor: macOSMajor, privateAPIConnected: privateAPIConnected),
      privateAPIConnected: privateAPIConnected, tier: tier)
  }

  /// The subscription page's card: only what a paid tier adds, on the release asked about.
  ///
  /// Not `listing` filtered afterwards, because the two cards answer different questions.
  /// `listing` is "what can THIS Mac do"; this is "what would subscribing add on macOS N",
  /// and N is whatever the reader picked, so the free capabilities and the upgrade groups are
  /// noise here. What the chosen release cannot run is not listed at all: it is not something
  /// a subscription adds there. It is COUNTED instead, so picking an older release reads as
  /// "fewer on this one" rather than as the list quietly shrinking.
  ///
  /// The rows are assessed exactly as on the Private API card, so the helper outranks the tier
  /// here as it does there: a server whose helper is not set up sees a padlock, not an offer.
  /// What the running Messages reported missing stays in its group, marked so, because it is
  /// the release asked about and not one an upgrade fixes; `conditions` carries a report only
  /// for this Mac's own release.
  package static func subscriptionListing(
    _ conditions: CapabilityConditions, privateAPIConnected: Bool, tier: SubscriptionTier?
  ) -> [FeatureListEntry] {
    let paid = all.filter { $0.minimumTier != nil }
    let reachable = paid.filter { conditions.runsHere($0) || conditions.reported($0) == false }
    let later = paid.filter { !reachable.contains($0) }
    var entries: [FeatureListEntry] = []

    if !privateAPIConnected && !reachable.isEmpty {
      entries.append(.note("Each of these also needs the Private API, which is free to set up."))
    }
    for group in grouped(reachable) {
      entries.append(.heading(group.category.rawValue, isProminent: false))
      entries += group.capabilities.map {
        .feature($0, FeatureAvailability(conditions.assess($0, tier: tier), of: $0))
      }
    }
    if !later.isEmpty {
      if !reachable.isEmpty { entries.append(.separator) }
      let count = later.count == 1 ? "1 more needs" : "\(later.count) more need"
      entries.append(.note("\(count) a newer macOS. Choose one above to see what it adds."))
    }
    return entries
  }

  /// The releases worth offering in a picker: every release a capability names as its
  /// minimum, plus the one this Mac runs.
  ///
  /// Derived rather than listed, so a capability declared for a new release adds that
  /// release to the picker with nothing else edited. The floor is in the set because the
  /// capabilities available everywhere declare it. A release that adds nothing (other than
  /// this Mac's) is left out: it would show exactly what the one below it shows.
  package static func comparableReleases(
    including current: Int = currentMacOSMajor
  ) -> [Int] {
    Set(all.map(\.minimumMacOS)).union([current]).sorted()
  }
}

extension Array where Element == FeatureListEntry {

  /// How many features this listing holds.
  package var featureCount: Int { count { $0.isFeature } }

  /// Whether any row is something this Mac cannot do today for a reason other than setup or
  /// a subscription: a newer macOS, or what the running Messages lacks.
  package var hasRowsBeyondThisMac: Bool {
    contains { $0.availability == .needsNewerMacOS || $0.availability == .missingFromMessages }
  }

  /// The first `limit` features, with their headings, never ending on anything but a feature.
  ///
  /// Returns the whole list when it already fits, so a caller can compare counts to decide
  /// whether there is anything to expand.
  package func collapsed(toFeatures limit: Int) -> [FeatureListEntry] {
    guard featureCount > limit else { return self }
    var shown: [FeatureListEntry] = []
    var features = 0
    for entry in self {
      if entry.isFeature {
        if features == limit { break }
        features += 1
      }
      shown.append(entry)
    }
    while let last = shown.last, !last.isFeature { shown.removeLast() }
    return shown
  }
}
