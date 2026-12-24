//  ServerResponses
//  What the v2 server routes answer with: an alert with everything it carries, the
//  subscription this server holds, and an edited webhook.
//
//  The alert and the webhook keep `camelCase` (`keyCasing = .asDeclared`): each is the v1
//  entity with fields added (the alert) or the same record (the webhook), and a client reads
//  one set of key names whichever version it called.

import BBCore

/// An alert, with everything it carries. `id` is the same integer v1 reports, so a client
/// marking alerts read over either version names them the same way.
package struct AlertResponse: ResponseShape {
  package let id: Int
  package let severity: String
  package let title: String
  package let body: String
  package let source: String
  package let isRead: Bool
  package let created: String
  package let updated: String
  package let occurrenceCount: Int
  package let lastOccurredAt: String
  package let actions: [String]
  package let readAt: String?
  package let dedupeKey: String?
  package let diagnostics: String?

  package static var keyCasing: ResponseKeyCasing { .asDeclared }

  package init(
    id: Int, severity: String, title: String, body: String, source: String, isRead: Bool,
    created: String, updated: String, occurrenceCount: Int, lastOccurredAt: String,
    actions: [String], readAt: String?, dedupeKey: String?, diagnostics: String?
  ) {
    self.id = id
    self.severity = severity
    self.title = title
    self.body = body
    self.source = source
    self.isRead = isRead
    self.created = created
    self.updated = updated
    self.occurrenceCount = occurrenceCount
    self.lastOccurredAt = lastOccurredAt
    self.actions = actions
    self.readAt = readAt
    self.dedupeKey = dedupeKey
    self.diagnostics = diagnostics
  }

  package static let example = Self(
    id: 42, severity: "warning", title: "Private API helper not injected",
    body: "Messages restarted and the helper was not injected again.",
    source: Subsystem.privateAPI.rawValue,
    isRead: true, created: "2026-09-03T00:41:59.000Z", updated: "2026-09-03T01:41:59.000Z",
    occurrenceCount: 3, lastOccurredAt: "2026-09-03T01:41:59.000Z",
    actions: ["open-logs", "relaunch"], readAt: "2026-09-03T01:41:59.000Z",
    dedupeKey: AlertKey.privateAPIInjection.rawValue, diagnostics: "code: E1")

  package static let fieldDescriptions = [
    "id": "The alert's integer id, the same one v1 reports. Send it to `POST read`.",
    "severity":
      "The real severity: `info`, `warning`, `error` or `critical`, not v1's folded three.",
    "title": "The alert's title, kept apart from its body.",
    "body": "What happened, as a sentence or two for a person.",
    "source": "The part of the server that raised it.",
    "isRead": "Whether it has been marked read.",
    "created": "When it was first raised, ISO 8601.",
    "updated": "When it last changed, ISO 8601.",
    "occurrenceCount":
      "How many times it has been raised: repeated raises coalesce into one alert.",
    "lastOccurredAt": "When it was last raised, ISO 8601.",
    "actions": "The remedies a client can offer, by stable name (`open-logs`, `relaunch`).",
    "readAt": "When it was marked read, ISO 8601. Null while it is unread.",
    "dedupeKey": "The key repeated raises coalesce under. Null for an alert that never does.",
    "diagnostics":
      "The redacted diagnostic report: a setting marked secret reads as bullets. Null "
      + "when the alert carries none.",
  ]
}

/// One tier this build knows about.
package struct SubscriptionTierResponse: ResponseShape {
  package let id: String
  package let rank: Int
  package let name: String
  package let purchaseUrl: String

  package init(id: String, rank: Int, name: String, purchaseUrl: String) {
    self.id = id
    self.rank = rank
    self.name = name
    self.purchaseUrl = purchaseUrl
  }

  package static let example = Self(
    id: "pro", rank: 1, name: "Pro", purchaseUrl: "https://bluebubbles.app/pricing")

  package static let fieldDescriptions = [
    "id": "The tier's stable id, which a gated route's 402 names as `required_tier`.",
    "rank": "Its order: a higher rank includes everything a lower one does.",
    "name": "Its name, for a person.",
    "purchase_url": "Where to buy it.",
  ]
}

/// The subscription this server holds. Never the license key, the customer id or the token.
package struct SubscriptionResponse: ResponseShape {
  package let tier: String?
  package let status: String
  package let isPerpetual: Bool
  package let features: [String]
  package let availableTiers: [SubscriptionTierResponse]
  @OmittedWhenNil package var subscriptionEndsAt: Int?
  @OmittedWhenNil package var refreshFailingSince: Int?

  package init(
    tier: String?, status: String, isPerpetual: Bool, features: [String],
    availableTiers: [SubscriptionTierResponse], subscriptionEndsAt: Int?,
    refreshFailingSince: Int?
  ) {
    self.tier = tier
    self.status = status
    self.isPerpetual = isPerpetual
    self.features = features
    self.availableTiers = availableTiers
    self.subscriptionEndsAt = subscriptionEndsAt
    self.refreshFailingSince = refreshFailingSince
  }

  package static let example = Self(
    tier: "pro", status: "active", isPerpetual: false, features: ["early-access"],
    availableTiers: [SubscriptionTierResponse.example], subscriptionEndsAt: 1_791_000_000_000,
    refreshFailingSince: 1_788_396_119_000)

  package static let fieldDescriptions = [
    "tier": "The tier held, by id. Null with no license.",
    "status":
      "The license state: `none`, `active`, `expired`, `unverifiable` and the rest of "
      + "`LicenseStatus`'s names.",
    "is_perpetual":
      "Whether the purchase never ends. Distinguishes \"never ends\" from \"no end is "
      + "known\", which `subscription_ends_at` alone cannot.",
    "features": "Feature ids granted beyond the tier. Empty in normal operation.",
    "available_tiers":
      "Every tier this build knows, lowest first. Render what is here rather than a tier "
      + "the client was built knowing about.",
    "subscription_ends_at":
      "When the subscription period ends, in epoch milliseconds. Absent for a perpetual "
      + "purchase and for no license.",
    "refresh_failing_since":
      "When checking the license started failing, in epoch milliseconds. Absent while "
      + "checks succeed.",
  ]
}

/// A webhook: the same record the v1 create route answers with.
package struct WebhookResponse: ResponseShape {
  package let id: Int64
  package let url: String
  /// The stored event list, sent as it is stored: a JSON array of event names.
  package let events: JSONValue
  package let created: String
  package let followRedirects: Bool
  package let hasSigningSecret: Bool

  package static var keyCasing: ResponseKeyCasing { .asDeclared }

  package init(
    id: Int64, url: String, events: JSONValue, created: String, followRedirects: Bool,
    hasSigningSecret: Bool
  ) {
    self.id = id
    self.url = url
    self.events = events
    self.created = created
    self.followRedirects = followRedirects
    self.hasSigningSecret = hasSigningSecret
  }

  package static let example = Self(
    id: 7, url: "https://example.com/hook",
    events: .array([.string("new-message"), .string("updated-message")]),
    created: "2026-09-03T00:41:59.000Z", followRedirects: false, hasSigningSecret: true)

  package static let fieldDescriptions = [
    "id": "The webhook's id: the `:id` this route and the delete route take.",
    "url": "Where events are delivered.",
    "events": "The event names it receives. `[\"*\"]` is every event.",
    "created": "When it was registered, ISO 8601, as the v1 webhook routes send it.",
    "followRedirects": "Whether delivery may follow a redirect.",
    "hasSigningSecret":
      "Whether deliveries are signed. Never the secret, which is shown once, in the "
      + "response that set it.",
  ]
}

extension ResponseDeclaration {
  /// What `GET /api/v2/server/alert` answers with.
  package static let serverAlertsV2 = Self.list(
    AlertResponse.self,
    summary:
      "The newest alerts, with everything an alert carries: its real severity, title and "
      + "body apart, the remedies to offer and how often it recurred.")

  /// What `POST /api/v2/server/alert/read` answers with.
  package static let serverMarkAlertReadV2 = Self.empty(
    summary: "Nothing. The named alerts are marked read.")

  /// What `GET server/subscription` answers with.
  package static let serverSubscription = Self.object(
    SubscriptionResponse.self,
    summary:
      "The subscription this server holds, so a client can hide or explain a paid feature "
      + "before a route refuses it with a 402. Answered on an unlicensed server too: that "
      + "answer is the useful one.")

  /// What `PUT /api/v2/webhook/:id` answers with.
  package static let webhookUpdate = Self.object(
    WebhookResponse.self,
    summary:
      "The webhook as it reads after the edit, in the shape `POST /api/v1/webhook` answers "
      + "with. A field left out of the request is left as it was.")
}
