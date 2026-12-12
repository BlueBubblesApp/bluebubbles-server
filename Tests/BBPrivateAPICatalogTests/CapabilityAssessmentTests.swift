//  CapabilityAssessmentTests
//  What `PrivateAPICapability.assess` says stands in a capability's way, and that it agrees
//  with the features card wherever the two answer the same question.
//
//  The assessment is what `GET /api/v2/server/capabilities` reports, and the card is what the
//  app draws. Both are decided from one `CapabilityConditions`, so a client and the person at
//  the Mac are told the same first thing; the agreement tests below fail the moment the card
//  draws a row from anything else, the helper's report included.

import BBLicenseModel
import BBPrivateAPICatalog
import BBPrivateAPIContract
import Foundation
import Testing

@Suite("Capability assessment")
struct CapabilityAssessmentTests {

  static let pro = LicenseStatus.active(
    EntitlementToken(
      version: 1, subject: "cus_test", tier: .pro, features: [], machine: "m",
      issuedAt: .init(timeIntervalSince1970: 0), expiresAt: .init(timeIntervalSince1970: 100),
      subscriptionEndsAt: nil, identifier: "tok_test", isPerpetual: true))

  @Test("Every unmet requirement is listed, macOS first, then the helper, then the tier")
  func everyReasonInOrder() {
    let polls = PrivateAPICapability.polls
    let assessment = polls.assess(
      onMajorVersion: 15, reported: nil, helperConnected: false, license: .none)
    #expect(assessment.reasons == [.needsNewerMacOS, .needsPrivateAPI, .needsSubscription])
    #expect(assessment.source == .versionTable)
    #expect(assessment.subscriptionRefusal == .noLicense)
    #expect(!assessment.isAvailable)
  }

  @Test("The helper's report outranks the version table, in both directions")
  func reportWins() {
    let polls = PrivateAPICapability.polls
    // Reported present on a release the table says predates it.
    let present = polls.assess(
      onMajorVersion: 15, reported: true, helperConnected: true, license: Self.pro)
    #expect(present.reasons.isEmpty)
    #expect(present.source == .helperReport)
    #expect(present.subscriptionRefusal == nil)

    // Reported absent on a release the table says has it: a selector Apple removed.
    let absent = polls.assess(
      onMajorVersion: 27, reported: false, helperConnected: true, license: Self.pro)
    #expect(absent.reasons == [.notResolvedByHelper])
    #expect(absent.source == .helperReport)
  }

  @Test("A free capability is never refused for the license, whatever the license is")
  func freeIgnoresLicense() {
    for license in [LicenseStatus.none, .revoked, .unverifiable(since: nil)] {
      let assessment = PrivateAPICapability.replies.assess(
        onMajorVersion: 14, reported: nil, helperConnected: true, license: license)
      #expect(assessment.reasons.isEmpty)
      #expect(assessment.subscriptionRefusal == nil)
    }
  }

  @Test("A paid capability carries the 402's own reason, so unverifiable is not expired")
  func refusalReason() {
    let unverifiable = PrivateAPICapability.pinning.assess(
      onMajorVersion: 27, reported: nil, helperConnected: true,
      license: .unverifiable(since: nil))
    #expect(unverifiable.reasons == [.needsSubscription])
    #expect(unverifiable.subscriptionRefusal?.reason == "validation_unavailable")
  }

  @Test("FaceTime runs in FaceTime's helper and nothing else names both helpers' actions")
  func helperHost() {
    #expect(PrivateAPICapability.faceTime.helperHost == .faceTime)
    for capability in PrivateAPICapability.all {
      #expect(
        capability.messagesActions.isEmpty || capability.faceTimeActions.isEmpty,
        "\(capability.id) names actions in both helpers")
      if capability.id != PrivateAPICapability.faceTime.id {
        #expect(capability.helperHost == .messages, "\(capability.id)")
      }
    }
  }

  @Test("Category ids are unique and are the ones the wire documents")
  func categoryIDs() {
    let ids = PrivateAPICapability.Category.allCases.map(\.id)
    #expect(ids == ["messages", "reactions", "organizing", "facetime", "find-my"])
  }

  /// The card's answer for each row, as the assessment's first reason.
  private static func firstReason(_ availability: FeatureAvailability)
    -> CapabilityAssessment.Reason?
  {
    switch availability {
    case .available: nil
    case .needsPrivateAPI: .needsPrivateAPI
    case .needsNewerMacOS: .needsNewerMacOS
    case .missingFromMessages: .notResolvedByHelper
    case .needsSubscription: .needsSubscription
    }
  }

  @Test("Without a helper report, the first reason is what the features card draws")
  func agreesWithTheCard() {
    for major in [14, 15, 26, 27] {
      for connected in [false, true] {
        for license in [LicenseStatus.none, Self.pro] {
          let rows = PrivateAPICapability.listing(
            macOSMajor: major, privateAPIConnected: connected, tier: license.tier)
          var seen = 0
          for case .feature(let capability, let availability) in rows {
            seen += 1
            let assessment = capability.assess(
              onMajorVersion: major, reported: nil, helperConnected: connected,
              license: license)
            #expect(
              assessment.reasons.first == Self.firstReason(availability),
              "\(capability.id) on \(major), connected \(connected), tier \(license.name)")
          }
          #expect(seen == PrivateAPICapability.all.count)
        }
      }
    }
  }

  // MARK: - With the helper's report

  /// Every combination worth drawing: the four releases, each helper connected or not, and a
  /// report that is absent, all present, all missing, or present on one and missing on another.
  private static var everyCondition: [CapabilityConditions] {
    let facts = HelperCapability.allCases
    let reports: [HelperCapabilityReport?] = [
      nil,
      HelperCapabilityReport(resolved: Dictionary(uniqueKeysWithValues: facts.map { ($0, true) })),
      HelperCapabilityReport(
        resolved: Dictionary(uniqueKeysWithValues: facts.map { ($0, false) })),
      HelperCapabilityReport(resolved: [.polls: false, .sendLater: true]),
    ]
    let helpers: [Set<HelperHost>] = [[], [.messages], [.faceTime], [.messages, .faceTime]]
    return [14, 15, 26, 27].flatMap { major in
      helpers.flatMap { connected in
        reports.map {
          CapabilityConditions(macOSMajor: major, connectedHelpers: connected, helperReport: $0)
        }
      }
    }
  }

  @Test("Every row the card draws is the assessment's first reason for the same conditions")
  func cardIsTheAssessment() {
    for conditions in Self.everyCondition {
      for page in [false, true] {
        for tier in [SubscriptionTier?.none, .pro] {
          let rows = PrivateAPICapability.listing(conditions, privateAPIConnected: page, tier: tier)
          var seen = Set<String>()
          for case .feature(let capability, let availability) in rows {
            seen.insert(capability.id)
            let assessment = conditions.assess(capability, tier: tier)
            #expect(
              availability == FeatureAvailability(assessment, of: capability),
              "\(capability.id) under \(conditions), page connected \(page)")
            #expect(assessment.reasons.first == Self.firstReason(availability))
          }
          // Each capability once: a report moves a row between groups, never out of the card.
          #expect(seen.count == PrivateAPICapability.all.count)
          #expect(rows.featureCount == PrivateAPICapability.all.count)
        }
      }
    }
  }

  @Test("The subscription card's rows are the same assessment")
  func subscriptionCardIsTheAssessment() {
    for conditions in Self.everyCondition {
      for tier in [SubscriptionTier?.none, .pro] {
        let rows = PrivateAPICapability.subscriptionListing(
          conditions, privateAPIConnected: !conditions.connectedHelpers.isEmpty, tier: tier)
        for case .feature(let capability, let availability) in rows {
          #expect(
            availability
              == FeatureAvailability(conditions.assess(capability, tier: tier), of: capability))
        }
      }
    }
  }

  @Test("The card and the route agree for a license, not only for a tier")
  func cardAgreesWithTheRoute() {
    for conditions in Self.everyCondition {
      for license in [LicenseStatus.none, Self.pro, .revoked, .unverifiable(since: nil)] {
        let rows = PrivateAPICapability.listing(
          conditions, privateAPIConnected: true, tier: license.tier)
        for case .feature(let capability, let availability) in rows {
          // What `CapabilityReport` builds for the same facts.
          let route = conditions.assess(capability, license: license)
          #expect(
            Self.firstReason(availability) == route.reasons.first,
            "\(capability.id) under \(conditions), \(license.name)")
        }
      }
    }
  }

  @Test("A tier is refused exactly when the license it came from is")
  func tierRefusalIsTheLicenseRefusal() {
    let statuses: [LicenseStatus] = [
      .none, Self.pro, .expired(at: .init(timeIntervalSince1970: 0)), .revoked, .machineMismatch,
      .unverifiable(since: nil),
    ]
    for capability in PrivateAPICapability.all {
      for status in statuses {
        #expect(
          (capability.subscriptionRefusal(holding: status.tier) == nil)
            == (status.refusal(forRequired: capability.minimumTier) == nil),
          "\(capability.id), \(status.name)")
      }
    }
  }

  @Test("A helper reporting a feature missing where the table has it is drawn missing")
  func reportedMissingOnARelease() throws {
    // Polls are in the table from macOS 26; this Messages helper looked and did not find them.
    let polls = PrivateAPICapability.polls
    #expect(polls.isAvailable(on: 27))
    let conditions = CapabilityConditions(
      macOSMajor: 27, connectedHelpers: [.messages, .faceTime],
      helperReport: HelperCapabilityReport(resolved: [.polls: false]))
    let rows = PrivateAPICapability.listing(conditions, privateAPIConnected: true, tier: .pro)

    let row = try #require(rows.first { $0.id == "feature:\(polls.id)" })
    #expect(row.availability == .missingFromMessages)
    #expect(conditions.assess(polls, license: Self.pro).reasons == [.notResolvedByHelper])
    // Listed under its own heading, after everything that works, not among it.
    let heading = try #require(
      rows.firstIndex { $0 == .heading(PrivateAPICapability.missingHeading, isProminent: false) })
    let index = try #require(rows.firstIndex(of: row))
    #expect(index > heading)
    #expect(
      rows[..<heading].allSatisfy { $0.availability == nil || $0.availability == .available })
    #expect(rows.hasRowsBeyondThisMac)

    // The version table alone says the opposite, which is the disagreement this removes.
    let table = PrivateAPICapability.listing(macOSMajor: 27, privateAPIConnected: true, tier: .pro)
    #expect(table.first { $0.id == row.id }?.availability == .available)
  }

  @Test("A helper reporting a feature present before the table's release lists it as working")
  func reportedPresentEarly() throws {
    let polls = PrivateAPICapability.polls
    #expect(!polls.isAvailable(on: 15))
    let conditions = CapabilityConditions(
      macOSMajor: 15, connectedHelpers: [.messages],
      helperReport: HelperCapabilityReport(resolved: [.polls: true]))
    let rows = PrivateAPICapability.listing(conditions, privateAPIConnected: true, tier: .pro)
    let index = try #require(rows.firstIndex { $0.id == "feature:\(polls.id)" })
    #expect(rows[index].availability == .available)
    // Above every upgrade heading: it is not something an upgrade would add.
    let firstUpgrade = rows.firstIndex {
      if case .heading(let text, true) = $0 { return text.hasPrefix("Upgrade") }
      return false
    }
    #expect(firstUpgrade.map { index < $0 } ?? true)
  }

  @Test("A capability runs in its own helper: FaceTime's row locks while only Messages is up")
  func perHelperConnection() throws {
    let conditions = CapabilityConditions(
      macOSMajor: 27, connectedHelpers: [.messages], helperReport: nil)
    let rows = PrivateAPICapability.listing(conditions, privateAPIConnected: true, tier: .pro)
    let faceTime = try #require(
      rows.first { $0.id == "feature:\(PrivateAPICapability.faceTime.id)" })
    #expect(faceTime.availability == .needsPrivateAPI)
  }
}
