//  CapabilityReport
//  What `GET /api/v2/server/capabilities` answers: every capability in the catalog, whether
//  it can be used on this server now, and why not.
//
//  EXISTS SO A CLIENT NEVER HAS TO DISCOVER A FEATURE BY CALLING IT. A route that refuses is
//  the last resort; a client that can ask first hides or explains the feature before anyone
//  taps it. `SubscriptionReport` answers that for the license alone. This answers it for
//  everything a capability depends on, the license included, in one read.
//
//  FEATURES, NOT SELECTORS. The catalog (`PrivateAPICapability.all`) maps each thing a person
//  would notice to the class or selector that decides it on each release, and the helper's
//  report says which of those resolved in the running Messages. Both stay behind this type:
//  a selector name on the wire would be a contract that every macOS release breaks, and a
//  client can do nothing with one that it cannot do with `not_resolved_by_helper`. The
//  helper's missing-selector list (`HelperMissingSelectorReport`) stays in the log and on the
//  app's Private API card, which are for a person debugging this Mac.
//
//  ONE SOURCE PER FACT, and each is the one a route reads, so this cannot say "available"
//  about something a route then refuses. The helper's report is what every version gate
//  reads first (`MessagesDoor.reported(_:)`); whether a helper is connected is the
//  connection's own answer, per app; the tier is `LicenseStatus.refusal(forRequired:)`, the
//  license stage's decision; and whether chat.db is readable is whether the interfaces exist,
//  which is what the chat-database stage refuses on. Nothing here probes anything.
//
//  The server-level facts are the three that decide a capability or a whole family of
//  routes and that a client cannot otherwise learn without being refused. Contacts access, the
//  search index and Find My's feature flag are deliberately absent: no capability in the
//  catalog depends on one, each reaches a client as the refusal of the routes it affects, and
//  listing them here would be a second answer to keep in step with that one.

import BBLicenseModel
import BBPrivateAPICatalog
import BBPrivateAPIContract
import BBRouteContract
import Foundation

package struct CapabilityReport: Sendable, Equatable {

  /// One capability and what stands in its way.
  package struct Entry: Sendable, Equatable {
    package let capability: PrivateAPICapability
    package let assessment: CapabilityAssessment
  }

  package let macOSMajor: Int
  package let messagesHelperConnected: Bool
  package let faceTimeHelperConnected: Bool
  /// Whether the Messages helper sent a capability report when it registered.
  package let helperReportedCapabilities: Bool
  package let messageDatabaseReadable: Bool
  /// In catalog order, which is display order.
  package let entries: [Entry]

  /// Assesses `catalog` against what is known. Pure: every input is a value.
  package init(
    macOSMajor: Int,
    messagesHelperConnected: Bool,
    faceTimeHelperConnected: Bool,
    helperReport: HelperCapabilityReport?,
    messageDatabaseReadable: Bool,
    license: LicenseStatus,
    catalog: [PrivateAPICapability] = PrivateAPICapability.all
  ) {
    self.macOSMajor = macOSMajor
    self.messagesHelperConnected = messagesHelperConnected
    self.faceTimeHelperConnected = faceTimeHelperConnected
    self.helperReportedCapabilities = helperReport != nil
    self.messageDatabaseReadable = messageDatabaseReadable
    // The same value the app's features cards assess against, so the two cannot disagree.
    var connected: Set<HelperHost> = []
    if messagesHelperConnected { connected.insert(.messages) }
    if faceTimeHelperConnected { connected.insert(.faceTime) }
    let conditions = CapabilityConditions(
      macOSMajor: macOSMajor, connectedHelpers: connected, helperReport: helperReport)
    self.entries = catalog.map { capability in
      Entry(capability: capability, assessment: conditions.assess(capability, license: license))
    }
  }

  /// The report for this server as it is now.
  ///
  /// - Parameters:
  ///   - helper: the Private API connection, or nil when the Private API is not running.
  ///   - messageDatabaseReadable: whether the interfaces over chat.db exist.
  ///   - license: this server's license status.
  package static func current(
    helper: (any PrivateAPIConnection)?,
    messageDatabaseReadable: Bool,
    license: LicenseStatus,
    macOSMajor: Int = PrivateAPICapability.currentMacOSMajor
  ) async -> CapabilityReport {
    CapabilityReport(
      macOSMajor: macOSMajor,
      messagesHelperConnected: await helper?.isConnected(to: .messages) ?? false,
      faceTimeHelperConnected: await helper?.isConnected(to: .faceTime) ?? false,
      helperReport: await helper?.reportedCapabilities(of: .messages),
      messageDatabaseReadable: messageDatabaseReadable,
      license: license)
  }

  /// What `GET server/capabilities` sends.
  package static func serialize(_ report: CapabilityReport) -> CapabilitiesResponse {
    CapabilitiesResponse(
      macosMajor: report.macOSMajor,
      macosName: PrivateAPICapability.releaseName(report.macOSMajor),
      server: ServerCapabilityStateResponse(
        messagesHelperConnected: report.messagesHelperConnected,
        facetimeHelperConnected: report.faceTimeHelperConnected,
        helperReportedCapabilities: report.helperReportedCapabilities,
        messageDatabaseReadable: report.messageDatabaseReadable),
      capabilities: report.entries.map { entry in
        let capability = entry.capability
        let assessment = entry.assessment
        return CapabilityResponse(
          id: capability.id, title: capability.title, summary: capability.summary,
          category: capability.category.id, categoryTitle: capability.category.rawValue,
          available: assessment.isAvailable, reasons: assessment.reasons.map(\.rawValue),
          answeredBy: assessment.source.rawValue, helper: wireName(of: capability.helperHost),
          minimumMacos: capability.minimumMacOS, minimumTier: capability.minimumTier?.id,
          subscriptionRefusal: assessment.subscriptionRefusal?.reason)
      })
  }

  /// A helper's name on the wire. Not `HelperHost.rawValue`, which is the app's bundle
  /// identifier: a client is told which helper, not which bundle.
  static func wireName(of host: HelperHost) -> String {
    switch host {
    case .messages: "messages"
    case .faceTime: "facetime"
    }
  }
}
