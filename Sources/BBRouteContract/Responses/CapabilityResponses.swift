//  CapabilityResponses
//  What `GET /api/v2/server/capabilities` answers with: what this server can do, by feature,
//  and the three facts about the server that decide it.
//
//  Every value is a stable id or a fact, never a selector or a class name. Which selectors
//  decide a capability on which release is the catalog's internal business, and it changes
//  with every macOS; a client that branched on one would break on the next release. The
//  helper's raw missing-selector list stays in the log and on the app's Private API card.

import BBCore

/// The whole report.
package struct CapabilitiesResponse: ResponseShape {
  package let macosMajor: Int
  package let macosName: String
  package let server: ServerCapabilityStateResponse
  package let capabilities: [CapabilityResponse]

  package init(
    macosMajor: Int, macosName: String, server: ServerCapabilityStateResponse,
    capabilities: [CapabilityResponse]
  ) {
    self.macosMajor = macosMajor
    self.macosName = macosName
    self.server = server
    self.capabilities = capabilities
  }

  package static let example = Self(
    macosMajor: 15, macosName: "macOS Sequoia (15)", server: .example,
    capabilities: [CapabilityResponse.example, CapabilityResponse.availableExample])

  package static let fieldDescriptions = [
    "macos_major": "The macOS major version this server runs on, which the version table reads.",
    "macos_name": "The same release, named for a person: `macOS Sequoia (15)`.",
    "server": "The facts about this server that decide the capabilities below.",
    "capabilities":
      "Every capability this build knows, in display order. A client renders what is here "
      + "rather than a list it was built with.",
  ]
}

/// What the server knows about itself that decides a capability, each from the one place the
/// routes read it.
package struct ServerCapabilityStateResponse: ResponseShape {
  package let messagesHelperConnected: Bool
  package let facetimeHelperConnected: Bool
  package let helperReportedCapabilities: Bool
  package let messageDatabaseReadable: Bool

  package init(
    messagesHelperConnected: Bool, facetimeHelperConnected: Bool,
    helperReportedCapabilities: Bool, messageDatabaseReadable: Bool
  ) {
    self.messagesHelperConnected = messagesHelperConnected
    self.facetimeHelperConnected = facetimeHelperConnected
    self.helperReportedCapabilities = helperReportedCapabilities
    self.messageDatabaseReadable = messageDatabaseReadable
  }

  package static let example = Self(
    messagesHelperConnected: true, facetimeHelperConnected: false,
    helperReportedCapabilities: true, messageDatabaseReadable: true)

  package static let fieldDescriptions = [
    "messages_helper_connected":
      "Whether the Private API helper in Messages is connected. False means every route "
      + "that `requires` the Private API answers 500 with the helper-unavailable message.",
    "facetime_helper_connected":
      "Whether the Private API helper in FaceTime is connected. It is injected only while "
      + "the FaceTime Private API switch is on.",
    "helper_reported_capabilities":
      "Whether the Messages helper has reported which capabilities resolved in the Messages "
      + "it runs in. While false, every `answered_by` is `version_table`.",
    "message_database_readable":
      "Whether the iMessage database can be read. False, almost always for want of Full "
      + "Disk Access, means every route that reads messages, chats or handles answers 503.",
  ]
}

/// One capability, and whether it can be used here.
package struct CapabilityResponse: ResponseShape {
  package let id: String
  package let title: String
  package let summary: String
  package let category: String
  package let categoryTitle: String
  package let available: Bool
  package let reasons: [String]
  package let answeredBy: String
  package let helper: String
  package let minimumMacos: Int
  package let minimumTier: String?
  package let subscriptionRefusal: String?

  package init(
    id: String, title: String, summary: String, category: String, categoryTitle: String,
    available: Bool, reasons: [String], answeredBy: String, helper: String, minimumMacos: Int,
    minimumTier: String?, subscriptionRefusal: String?
  ) {
    self.id = id
    self.title = title
    self.summary = summary
    self.category = category
    self.categoryTitle = categoryTitle
    self.available = available
    self.reasons = reasons
    self.answeredBy = answeredBy
    self.helper = helper
    self.minimumMacos = minimumMacos
    self.minimumTier = minimumTier
    self.subscriptionRefusal = subscriptionRefusal
  }

  package static let example = Self(
    id: "polls", title: "Polls",
    summary: "Create a poll in a group and collect votes from everyone in it.",
    category: "messages", categoryTitle: "Messages", available: false,
    reasons: ["needs_newer_macos", "needs_subscription"], answeredBy: "version_table",
    helper: "messages", minimumMacos: 26, minimumTier: "pro", subscriptionRefusal: "no_license")

  package static let availableExample = Self(
    id: "emoji-reactions", title: "Emoji reactions",
    summary: "React with any emoji, not just the six built-in tapbacks.",
    category: "reactions", categoryTitle: "Reactions & stickers", available: true, reasons: [],
    answeredBy: "helper_report", helper: "messages", minimumMacos: 15, minimumTier: nil,
    subscriptionRefusal: nil)

  package static var otherExamples: [Self] { [availableExample] }

  package static let fieldDescriptions = [
    "id":
      "The capability's stable id (`polls`, `send-later`). Renaming one is a breaking change.",
    "title": "What to call it on screen. Sentence case, no trailing period.",
    "summary": "One line saying what it does, for a person.",
    "category":
      "The group it belongs to, by stable id: `messages`, `reactions`, `organizing`, "
      + "`facetime` or `find-my`.",
    "category_title": "The group's heading, for a person. May be reworded; `category` will not.",
    "available":
      "Whether a client may offer it now: true exactly when `reasons` is empty.",
    "reasons":
      "Every unmet requirement, in the order to resolve them, so the first is the one to "
      + "show: `needs_newer_macos` (see `minimum_macos`), `not_resolved_by_helper` (the "
      + "running Messages lacks what it needs, whatever the release), `needs_private_api` "
      + "(the helper named by `helper` is not connected) and `needs_subscription` (see "
      + "`minimum_tier` and `subscription_refusal`).",
    "answered_by":
      "Where the macOS half of the answer came from: `helper_report`, what the running "
      + "Messages helper found when it checked, or `version_table`, `minimum_macos` against "
      + "this release, used when no helper has reported on this capability.",
    "helper": "The helper its routes run in: `messages` or `facetime`.",
    "minimum_macos": "The oldest macOS major version that has it. 14 means every supported one.",
    "minimum_tier":
      "The subscription tier its routes require, by id. Null for a free capability.",
    "subscription_refusal":
      "The `reason` a gated route's 402 would carry right now (`no_license`, "
      + "`license_expired`, `validation_unavailable` and the rest). Null when the license "
      + "is not what stands in the way.",
  ]
}

extension ResponseDeclaration {
  /// What `GET /api/v2/server/capabilities` answers with.
  package static let serverCapabilities = Self.object(
    CapabilitiesResponse.self,
    summary:
      "What this server can do, by feature: each capability, whether a client may offer it "
      + "now, and every reason it cannot, so a client hides or explains a feature before a "
      + "route refuses it.")
}
