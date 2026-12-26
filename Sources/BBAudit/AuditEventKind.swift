//  AuditEventKind
//  Every kind of event the audit log records, and what each one carries.
//
//  The catalog is a closed enum rather than free text for the reason every other
//  vocabulary in this server is: a kind is what a SIEM rule matches on, so two spellings of
//  one event are two rules that each miss half the occurrences. Adding a kind means adding a
//  case here, which makes the switches below exhaustive, including the one that says what
//  `docs/AUDIT_LOG.md` says about it (`documentation`).
//
//  Each kind declares the METADATA FIELDS it carries. That declaration is the schema a person
//  writing a query against the JSON column (in Postgres, in Splunk, in a CSV) reads, and the
//  page's catalog is generated from it by `swift run bb-docs emit` rather than written beside
//  it: a field an emitter writes and nobody documented is a column nobody can find, and a
//  hand-written catalog is one that misses the next field.
//
//  The raw values are a contract once a receiver has stored them: renaming a case is free,
//  changing its string is a break for every rule written against it.
//
//  See `docs/AUDIT_LOG.md`.

import Foundation

/// The group a kind belongs to, and the syslog `MSGID`.
package enum AuditCategory: String, Sendable, Hashable, Codable, CaseIterable {
  /// A credential presented and judged.
  case authentication = "auth"
  /// The blocklist and the allowlist.
  case accessControl = "access_control"
  case settings
  /// A service's lifecycle and its switch.
  case service
  /// A state-changing API request.
  case api
  case webhook
  case scheduledMessage = "scheduled_message"
  /// The subscription: what the server is entitled to, how that moved, and what it refused
  /// for want of it. Spelled as the wire spells `license_key` and `license_expired`, so one
  /// vocabulary reaches a SIEM.
  case license
  /// The audit log's own lifecycle: recording, retention, export, forwarding.
  case audit
  /// The MCP server: what an assistant called, what it was refused, and the access tokens.
  case mcp

  /// What the category covers, for the categories table in `docs/AUDIT_LOG.md`.
  package var summary: String {
    switch self {
    case .authentication: "Authentication failures on either transport"
    case .accessControl: "The blocklist, the allowlist and the login throttle"
    case .settings: "Settings written or removed"
    case .service: "Services starting, stopping, failing, switched on or off"
    case .api: "Finished API requests"
    case .webhook: "Webhook registrations"
    case .scheduledMessage: "The scheduled-message queue"
    case .license: "The subscription: refusals, the entitlement moving, checks with the issuer"
    case .audit: "The audit log's own lifecycle"
    case .mcp:
      "The MCP server: tools an assistant called, sends refused, access tokens created and "
        + "revoked"
    }
  }

  /// What `docs/AUDIT_LOG.md` says under the category's heading in the catalog, before its
  /// kinds: what every kind in it shares. Nil when its kinds say it all. Markdown; links are
  /// relative to `docs/`.
  package var catalogNote: String? {
    switch self {
    case .authentication, .accessControl, .settings, .api: nil
    case .service:
      "Lifecycle records are written by the audit log service itself from the registry's "
        + "health snapshots, so a service that starts before the audit log does has no "
        + "`service.started` record in that run; `audit.recording_started` marks the point "
        + "from which they are complete. Actor: `system` / `service-registry`. Subject: the "
        + "service identifier."
    case .webhook: "Subject: the webhook row id."
    case .scheduledMessage:
      "Subject: the scheduled message's row id. The message's text and recipient are never "
        + "recorded."
    case .license:
      "What this server is entitled to, and what it refused for want of it. The vocabulary is "
        + "the API's: a `reason` here is the same string a client reads in a 402, and a status "
        + "is the same name `GET /api/v2/server/subscription` reports. Entering a key is not a "
        + "kind of its own: it is the `settings.changed` record whose subject is `license_key` "
        + "(the value withheld, as a secret's is), followed by the status move it caused."
    case .audit:
      "The audit log's own account of itself. Actor: `system` with the audit log's service "
        + "identifier, or `audit` for a record the recorder wrote on its own behalf."
    case .mcp:
      "The MCP server ([`MCP.md`](MCP.md)). Subject: the access token's row id, as "
        + "`mcp_client`. No record in this category carries a tool's arguments, its result or "
        + "the token."
    }
  }

  /// What a person reads in a filter.
  package var title: String {
    switch self {
    case .authentication: "Authentication"
    case .accessControl: "Access control"
    case .settings: "Settings"
    case .service: "Services"
    case .api: "API requests"
    case .webhook: "Webhooks"
    case .scheduledMessage: "Scheduled messages"
    case .license: "Subscription"
    case .audit: "Audit log"
    case .mcp: "MCP server"
    }
  }
}

/// The type of one metadata field, in the vocabulary a document reader needs.
package enum AuditFieldType: String, Sendable, Hashable {
  case string
  case integer
  case boolean
  case number
  /// A JSON array of strings.
  case stringArray = "array of strings"
  /// A JSON object whose keys are documented by the field's description.
  case object
}

/// One documented key of a kind's `metadata`.
package struct AuditMetadataField: Sendable, Hashable {
  package let name: String
  package let type: AuditFieldType
  package let description: String
  /// Whether the key may hold `null` rather than a value of its type.
  package let nullable: Bool

  package init(
    _ name: String, _ type: AuditFieldType, _ description: String, nullable: Bool = false
  ) {
    self.name = name
    self.type = type
    self.description = description
    self.nullable = nullable
  }

  /// The type as the document states it: `string`, or `string or null`.
  package var documentedType: String { nullable ? "\(type.rawValue) or null" : type.rawValue }
}

package enum AuditEventKind: String, Sendable, Hashable, Codable, CaseIterable {

  // MARK: Authentication

  /// A credential was presented and did not match.
  case credentialRejected = "auth.credential_rejected"
  /// A route that needs a credential was called without one.
  case credentialMissing = "auth.credential_missing"
  /// A request from a blocked client was refused before its credential was read.
  case requestBlocked = "auth.request_blocked"
  /// A valid credential lacked the scope the route requires.
  case scopeRefused = "auth.scope_refused"

  // MARK: Access control

  /// The failure threshold blocked a client for a while.
  case clientBlocked = "access_control.client_blocked"
  /// An operator blocked a client with no expiry.
  case clientBlockedPermanently = "access_control.client_blocked_permanently"
  case clientUnblocked = "access_control.client_unblocked"
  case blocksCleared = "access_control.blocks_cleared"
  case clientAllowlisted = "access_control.client_allowlisted"
  case allowlistEntryRemoved = "access_control.allowlist_entry_removed"
  /// Failures from an unidentifiable source crossed the global threshold.
  case loginsThrottled = "access_control.logins_throttled"

  // MARK: Settings

  case settingsChanged = "settings.changed"
  case settingsRemoved = "settings.removed"

  // MARK: Services

  case serviceStarted = "service.started"
  case serviceStopped = "service.stopped"
  case serviceFailed = "service.failed"
  /// The Integrations switch, or the setting behind it, turned a service on.
  case serviceEnabled = "service.enabled"
  case serviceDisabled = "service.disabled"

  // MARK: API

  /// A state-changing request (`POST`, `PUT`, `DELETE`) completed, however it ended. A
  /// read is recorded only when the operator asks for reads.
  case apiRequest = "api.request"

  // MARK: Webhooks

  case webhookCreated = "webhook.created"
  case webhookUpdated = "webhook.updated"
  case webhookDeleted = "webhook.deleted"

  // MARK: Scheduled messages

  case scheduledMessageCreated = "scheduled_message.created"
  case scheduledMessageUpdated = "scheduled_message.updated"
  case scheduledMessageDeleted = "scheduled_message.deleted"
  case scheduledMessageSent = "scheduled_message.sent"
  case scheduledMessageFailed = "scheduled_message.failed"

  // MARK: The subscription

  /// A gated route was refused because this server holds no entitlement for it. The 402's
  /// reason, the tier the route asked for and the tier held.
  case licenseRefused = "license.refused"
  /// The evaluated entitlement moved: a key entered, a token confirmed, a subscription ended,
  /// a refresh window exhausted, a license revoked or removed.
  case licenseStatusChanged = "license.status_changed"
  /// The issuer answered an exchange with a token.
  case licenseRefreshed = "license.refreshed"
  /// An exchange with the issuer produced no token. The entitlement in hand is untouched.
  case licenseRefreshFailed = "license.refresh_failed"
  /// The issuer reports the license disabled.
  case licenseRevoked = "license.revoked"
  /// The license was removed from this Mac.
  case licenseRemoved = "license.removed"

  // MARK: The audit log itself

  case recordingStarted = "audit.recording_started"
  case recordingStopped = "audit.recording_stopped"
  case retentionApplied = "audit.retention_applied"
  case exported = "audit.exported"
  /// The syslog receiver stopped accepting records.
  case forwardingFailed = "audit.forwarding_failed"
  case forwardingRestored = "audit.forwarding_restored"
  /// Records were lost: the forwarding queue overflowed, or the recorder's buffer did.
  case eventsDropped = "audit.events_dropped"
  /// Repeats of one refused client's record were counted rather than stored; see
  /// `AuditRepeatLimiter`.
  case repeatsSuppressed = "audit.repeats_suppressed"

  // MARK: The MCP server

  /// An assistant called a tool. That it happened, never what was asked or what came back.
  case mcpToolCalled = "mcp.tool_called"
  /// A send was refused by the sending rules: the switch, the grant, the chat allowlist, a
  /// chat that does not exist, the content bounds or the rate limit.
  case mcpSendRefused = "mcp.send_refused"
  /// An MCP access token was minted.
  case mcpClientCreated = "mcp.client_created"
  /// An MCP access token was revoked.
  case mcpClientRevoked = "mcp.client_revoked"
  /// What an MCP access token may do was changed.
  case mcpClientGrantsChanged = "mcp.client_grants_changed"
  /// The chats an MCP access token may send to were replaced or removed.
  case mcpClientAllowlistChanged = "mcp.client_allowlist_changed"

  package var category: AuditCategory {
    switch self {
    case .credentialRejected, .credentialMissing, .requestBlocked, .scopeRefused:
      .authentication
    case .clientBlocked, .clientBlockedPermanently, .clientUnblocked, .blocksCleared,
      .clientAllowlisted, .allowlistEntryRemoved, .loginsThrottled:
      .accessControl
    case .settingsChanged, .settingsRemoved:
      .settings
    case .serviceStarted, .serviceStopped, .serviceFailed, .serviceEnabled, .serviceDisabled:
      .service
    case .apiRequest:
      .api
    case .webhookCreated, .webhookUpdated, .webhookDeleted:
      .webhook
    case .scheduledMessageCreated, .scheduledMessageUpdated, .scheduledMessageDeleted,
      .scheduledMessageSent, .scheduledMessageFailed:
      .scheduledMessage
    case .licenseRefused, .licenseStatusChanged, .licenseRefreshed, .licenseRefreshFailed,
      .licenseRevoked, .licenseRemoved:
      .license
    case .recordingStarted, .recordingStopped, .retentionApplied, .exported, .forwardingFailed,
      .forwardingRestored, .eventsDropped, .repeatsSuppressed:
      .audit
    case .mcpToolCalled, .mcpSendRefused, .mcpClientCreated, .mcpClientRevoked,
      .mcpClientGrantsChanged, .mcpClientAllowlistChanged:
      .mcp
    }
  }

  /// The severity a record of this kind gets unless the emitter says otherwise.
  ///
  /// A refusal or a failure is at least a warning whatever the kind, which is why the
  /// outcome is an input: `api.request` is routine when it succeeds and worth a look when
  /// it did not.
  package func defaultSeverity(for outcome: AuditOutcome) -> AuditSeverity {
    let base: AuditSeverity =
      switch self {
      case .credentialRejected, .credentialMissing, .requestBlocked, .scopeRefused,
        .clientBlocked, .loginsThrottled, .serviceFailed, .scheduledMessageFailed,
        .forwardingFailed, .licenseRefused, .licenseRefreshFailed, .licenseRevoked,
        .mcpSendRefused:
        .warning
      case .eventsDropped:
        .critical
      case .clientBlockedPermanently, .clientUnblocked, .blocksCleared, .clientAllowlisted,
        .allowlistEntryRemoved, .settingsChanged, .settingsRemoved, .serviceStarted,
        .serviceStopped, .serviceEnabled, .serviceDisabled, .webhookCreated, .webhookUpdated,
        .webhookDeleted, .scheduledMessageCreated, .scheduledMessageUpdated,
        .scheduledMessageDeleted, .recordingStarted, .recordingStopped, .retentionApplied,
        .exported, .forwardingRestored, .repeatsSuppressed, .licenseStatusChanged,
        .licenseRemoved, .mcpClientCreated, .mcpClientRevoked, .mcpClientGrantsChanged,
        .mcpClientAllowlistChanged:
        .notice
      case .apiRequest, .scheduledMessageSent, .licenseRefreshed, .mcpToolCalled:
        .info
      }
    switch outcome {
    case .success: return base
    case .failure, .denied: return max(base, .warning)
    }
  }

  /// A short title for a list row or a filter.
  package var title: String {
    switch self {
    case .credentialRejected: "Credential rejected"
    case .credentialMissing: "Credential missing"
    case .requestBlocked: "Request blocked"
    case .scopeRefused: "Scope refused"
    case .clientBlocked: "Client blocked"
    case .clientBlockedPermanently: "Client blocked permanently"
    case .clientUnblocked: "Client unblocked"
    case .blocksCleared: "Blocks cleared"
    case .clientAllowlisted: "Client allowlisted"
    case .allowlistEntryRemoved: "Allowlist entry removed"
    case .loginsThrottled: "Logins throttled"
    case .settingsChanged: "Settings changed"
    case .settingsRemoved: "Settings removed"
    case .serviceStarted: "Service started"
    case .serviceStopped: "Service stopped"
    case .serviceFailed: "Service failed"
    case .serviceEnabled: "Service enabled"
    case .serviceDisabled: "Service disabled"
    case .apiRequest: "API request"
    case .webhookCreated: "Webhook created"
    case .webhookUpdated: "Webhook updated"
    case .webhookDeleted: "Webhook deleted"
    case .scheduledMessageCreated: "Scheduled message created"
    case .scheduledMessageUpdated: "Scheduled message updated"
    case .scheduledMessageDeleted: "Scheduled message deleted"
    case .scheduledMessageSent: "Scheduled message sent"
    case .scheduledMessageFailed: "Scheduled message failed"
    case .licenseRefused: "Subscription required"
    case .licenseStatusChanged: "Subscription status changed"
    case .licenseRefreshed: "Subscription confirmed"
    case .licenseRefreshFailed: "Subscription check failed"
    case .licenseRevoked: "License revoked"
    case .licenseRemoved: "License removed"
    case .recordingStarted: "Recording started"
    case .recordingStopped: "Recording stopped"
    case .retentionApplied: "Retention applied"
    case .exported: "Exported"
    case .forwardingFailed: "Forwarding failed"
    case .forwardingRestored: "Forwarding restored"
    case .eventsDropped: "Events dropped"
    case .repeatsSuppressed: "Repeats suppressed"
    case .mcpToolCalled: "MCP tool called"
    case .mcpSendRefused: "MCP send refused"
    case .mcpClientCreated: "MCP token created"
    case .mcpClientRevoked: "MCP token revoked"
    case .mcpClientGrantsChanged: "MCP token grants changed"
    case .mcpClientAllowlistChanged: "MCP token chats changed"
    }
  }

  /// What `docs/AUDIT_LOG.md` says about a record of this kind, after its name: when it is
  /// written, and its outcome, actor and subject where those are not the obvious ones.
  ///
  /// The catalog on that page is generated from this, `metadataFields` and the category's
  /// `catalogNote` by `swift run bb-docs emit`, so a new kind reaches the page with no row
  /// written by hand. Markdown; links are relative to `docs/`. Two kinds declared in one
  /// `case` and carrying the same fields are listed together.
  package var documentation: String {
    switch self {
    case .credentialRejected:
      "a credential was presented and did not match. Outcome `denied`. Actor: the client. "
        + "Subject: the client address, when known."
    case .credentialMissing:
      "a route that needs a credential was called without one. Over the socket, a "
        + "connection whose authentication grace period lapsed. Outcome `denied`."
    case .requestBlocked:
      "the caller is blocked, so the credential was never read. Outcome `denied`."
    case .scopeRefused:
      "the credential was valid and lacks a scope the route requires. Outcome `denied`."
    case .clientBlocked:
      "the failure threshold blocked a client. Actor: `system` / `access-control`, because "
        + "the block is the server's decision even though it happens inside a request. "
        + "Subject: the client."
    case .clientBlockedPermanently:
      "an operator blocked a client with no expiry. Subject: the client."
    case .clientUnblocked:
      "a block was lifted by hand. Subject: the client."
    case .blocksCleared:
      "every block was lifted at once."
    case .clientAllowlisted:
      "an address or range was added to the allowlist. Subject: the allowlist entry (the "
        + "CIDR)."
    case .allowlistEntryRemoved:
      "an allowlist entry was removed. Subject: the entry."
    case .loginsThrottled:
      "failures from a source nothing could identify (a proxy that forwards no client "
        + "address) crossed the global threshold. Outcome `denied`. Actor: `system` / "
        + "`access-control`."
    case .settingsChanged:
      "one or more settings were written. One record per write, however many keys it "
        + "touched. Subject: the setting, when exactly one key changed. Actor: whoever wrote "
        + "it: a client through the API, the operator through the app or the command line, or "
        + "a service (`system` with the service's identifier) writing its own bookkeeping."
    case .settingsRemoved:
      "one or more settings were deleted outright."
    case .serviceStarted:
      "a service came up (or came back up after a restart)."
    case .serviceStopped:
      "a running service stopped, or became inactive."
    case .serviceFailed:
      "a service reported a failure. Outcome `failure`. A repeated failure with the same "
        + "reason is one record."
    case .serviceEnabled, .serviceDisabled:
      "the switch on the Integrations screen (the `disabled_services` setting) moved for "
        + "this service. Written alongside the `settings.changed` record for the same write, "
        + "so a rule for \"the audit log was switched off\" does not have to parse a "
        + "comma-separated list out of a settings diff. Actor: whoever wrote the setting."
    case .apiRequest:
      "an API request finished. Every `POST`, `PUT` and `DELETE` is recorded; a `GET` only "
        + "when **Record Read-Only Requests** is on, because clients poll constantly and each "
        + "request is a row. Outcome: `success` for a status under 400, `denied` for 401, 402 "
        + "and 403, `failure` for anything else. Actor: the client. Subject: the route "
        + "template. `request_id` on this record is the one every record written while the "
        + "request was handled carries."
    case .webhookCreated, .webhookUpdated:
      "a webhook was registered or changed."
    case .webhookDeleted:
      "a webhook was removed."
    case .scheduledMessageCreated, .scheduledMessageUpdated:
      "a scheduled message was created or changed."
    case .scheduledMessageDeleted:
      "a scheduled message was removed, or the finished history was cleared at once."
    case .scheduledMessageSent:
      "the server sent it. Actor: `system` with the scheduler's service identifier."
    case .scheduledMessageFailed:
      "the server tried and could not send it. Outcome `failure`."
    case .licenseRefused:
      "a route that needs a subscription was called on a server that does not hold one, and "
        + "answered 402. Outcome `denied`. Actor: the client. Subject: the client address, "
        + "when known. Route: the template."
    case .licenseStatusChanged:
      "the evaluated entitlement moved. A key entered, a token confirmed, a subscription "
        + "period ending, a token no refresh has renewed, a revocation, a removal: each is one "
        + "move. Severity `notice` for a move into `active` or `none`, `warning` for a move "
        + "into any status that refuses. Actor: `system` with the subscription service's "
        + "identifier, whatever prompted the move, because the evaluation is the server's "
        + "own. The first evaluation of a run is recorded only when it found something; a "
        + "server with no key is silent."
    case .licenseRefreshed:
      "the issuer answered a check with a token. Severity `info`: the subscription service "
        + "checks once a day, and the Subscription page's Check Now does the same. Actor: "
        + "whoever asked: the service from its schedule, the operator from the page. Says what "
        + "was received, not what it means; the `license.status_changed` record beside it says "
        + "that, and is absent when nothing moved."
    case .licenseRefreshFailed:
      "a check with the issuer produced no token. Outcome `failure`. The entitlement in hand "
        + "is untouched: a token stays good for its window, and the status moves only when "
        + "that runs out. Actor: whoever asked."
    case .licenseRevoked:
      "the issuer reports the license disabled: a refund, a chargeback, a manual revocation. "
        + "Outcome `denied`, severity `warning`. Written once per revocation, not once per "
        + "daily check that repeats it. Actor: whoever asked."
    case .licenseRemoved:
      "the license was removed from this Mac. Actor: the operator, from the Subscription page."
    case .recordingStarted:
      "the audit log came on. Everything after this record in a run is complete; nothing "
        + "before it in that run was recorded."
    case .recordingStopped:
      "the audit log is going off, or the server is shutting down. The last record of a run."
    case .retentionApplied:
      "the daily sweep removed records older than the retention period. Written only when "
        + "something was removed."
    case .exported:
      "a copy of the log left the machine as a file. Actor: the operator."
    case .forwardingFailed:
      "records stopped reaching the syslog receiver. Outcome `failure`. One record per "
        + "outage, not one per retry; records keep being stored locally and queued for the "
        + "receiver."
    case .forwardingRestored:
      "records are reaching the receiver again."
    case .eventsDropped:
      "records were lost. Outcome `failure`, severity `critical`. The recorder's buffer and "
        + "the forwarder's queue are both bounded; past the cap the oldest waiting records "
        + "are dropped and the count is kept, and this record is written once the path is "
        + "flowing again, so a gap is visible to whoever reads the log rather than silent. In "
        + "the syslog copy it appears in the receiver's own stream, ahead of what followed "
        + "the gap."
    case .repeatsSuppressed:
      "a refused client's record repeated inside one window, and the repeats were counted "
        + "rather than stored. Outcome `denied`, severity `warning`. Actor, source, route and "
        + "subject are those of the record that opened the window, which is stored in full. "
        + "Written when the window closes, so `occurred_at` is the last counted repeat. A SIEM "
        + "rule counting refusals adds `suppressed_count` to the one stored record it sits "
        + "beside."
    case .mcpToolCalled:
      "an assistant called a tool. Outcome: `success`; `failure` when the tool could not "
        + "answer (an unknown chat, a database that cannot be read) or the call named a tool "
        + "the server does not have; `denied` when the token may not use the tool, has spent "
        + "its read budget, or was refused a send. Actor: the client. `request_id` joins it to "
        + "the request's own `api.request` record."
    case .mcpSendRefused:
      "the sending rules refused a send ([`MCP.md`](MCP.md#sending)). Outcome `denied`. "
        + "Actor: the client. Written beside the call's own `mcp.tool_called`, with the same "
        + "`request_id`. It never carries the chat the send named or what it would have said."
    case .mcpClientCreated:
      "an access token was minted. Actor: the operator."
    case .mcpClientRevoked:
      "an access token was revoked. Actor: the operator."
    case .mcpClientGrantsChanged:
      "what an access token may do was changed. Written only when its grants changed. "
        + "Actor: the operator."
    case .mcpClientAllowlistChanged:
      "the chats an access token may use were replaced, its allowlist removed, or whether the "
        + "list confines reading changed. Written only when one of them changed. Actor: the "
        + "operator."
    }
  }

  /// The `metadata` keys a record of this kind carries, each with its type and what it
  /// means. `AuditEventTests` checks that each is named once, in snake_case, with a
  /// description; `docs/AUDIT_LOG.md` lists them, generated by `swift run bb-docs emit`.
  package var metadataFields: [AuditMetadataField] {
    switch self {
    case .credentialRejected:
      return [
        .init(
          "reason", .string,
          "The server's own failure code: `auth.invalid_credential`, `auth.expired`, "
            + "`auth.revoked` over HTTP; `socket_handshake_rejected` or "
            + "`socket_connect_rejected` over the socket."),
        .init("transport", .string, "`http` or `socket`."),
      ]
    case .credentialMissing:
      return [.init("transport", .string, "`http` or `socket`.")]
    case .requestBlocked:
      return [.init("transport", .string, "`http` or `socket`.")]
    case .scopeRefused:
      return [.init("scope", .string, "The scope the route requires.")]
    case .clientBlocked:
      return [
        .init("failure_count", .integer, "Failures counted against the client in the window."),
        .init(
          "offence_count", .integer,
          "How many times this client has been blocked; the lockout grows with it."),
        .init("expires_at", .string, "When the block lapses, RFC 3339 UTC."),
        .init("reason", .string, "The last failure's reason."),
      ]
    case .clientBlockedPermanently:
      return [.init("reason", .string, "The operator's reason.")]
    case .clientUnblocked:
      return []
    case .blocksCleared:
      return [.init("count", .integer, "How many blocks were lifted.")]
    case .clientAllowlisted:
      return [.init("note", .string, "The operator's note, present only when one was given.")]
    case .allowlistEntryRemoved:
      return []
    case .loginsThrottled:
      return [.init("failure_count", .integer, "Unattributable failures in the window.")]
    case .settingsChanged:
      return [
        .init(
          "changes", .object,
          "One entry per key: `{ \"<key>\": { \"previous\": …, \"current\": … } }`. Values keep "
            + "their stored type (a number is a number, a flag a boolean). A secret's or a "
            + "confidential setting's values are `••••` on both sides; an unset value is "
            + "`null`."),
        .init(
          "keys", .stringArray,
          "The keys that changed, sorted, for filtering without walking `changes`."),
      ]
    case .settingsRemoved:
      return [.init("keys", .stringArray, "The keys that were removed.")]
    case .serviceStarted, .serviceStopped:
      return [
        .init(
          "service_name", .string,
          "The service's display name, as the Integrations screen shows it.")
      ]
    case .serviceFailed:
      return [
        .init("service_name", .string, "The service's display name."),
        .init("reason", .string, "The failure, as the registry reported it."),
      ]
    case .serviceEnabled, .serviceDisabled:
      return [.init("service_name", .string, "The service's display name.")]
    case .apiRequest:
      return [
        .init("method", .string, "The HTTP method."),
        .init(
          "handler", .string,
          "The handler identifier, such as `message.sendText`. Stable across releases where a "
            + "path may not be."),
        .init("status", .integer, "The HTTP status the client received."),
        .init("duration_ms", .integer, "How long the request took, in milliseconds."),
        .init(
          "authenticated", .boolean,
          "Whether a credential was accepted. False for a refused request and for the routes "
            + "that need none."),
      ]
    case .webhookCreated, .webhookUpdated:
      return [
        .init("url", .string, "The endpoint, with any credential in its query removed."),
        .init("events", .stringArray, "The events it subscribes to; `*` means all."),
        .init(
          "follow_redirects", .boolean,
          "Whether delivery follows a redirect, which changes where message content is sent."),
        .init(
          "signed", .boolean,
          "Whether deliveries carry an HMAC signature. Never the secret, which no record holds."
        ),
      ]
    case .webhookDeleted:
      return []
    case .scheduledMessageCreated, .scheduledMessageUpdated:
      return [
        .init("type", .string, "The scheduled action; `send-message` for every client so far."),
        .init("scheduled_for", .string, "When it is due, RFC 3339 UTC."),
        .init("recurring", .boolean, "Whether it repeats."),
        .init(
          "mcp_client_id", .integer,
          "The row id of the MCP access token whose assistant scheduled it. Present only "
            + "for a message an assistant scheduled."),
      ]
    case .scheduledMessageDeleted:
      return [
        .init(
          "count", .integer,
          "How many rows went. Present only when the finished history was cleared at once.")
      ]
    case .scheduledMessageSent:
      return [
        .init("type", .string, "The scheduled action."),
        .init(
          "next_occurrence", .string,
          "When the series fires next, RFC 3339 UTC, or `null` for a one-shot.", nullable: true),
      ]
    case .scheduledMessageFailed:
      return [
        .init("type", .string, "The scheduled action."),
        .init("reason", .string, "Why the send failed."),
      ]
    case .licenseRefused:
      return [
        .init(
          "reason", .string,
          "Why, as the 402 spells it: `no_license`, `license_expired`, `license_revoked`, "
            + "`tier_insufficient`, `machine_mismatch` or `validation_unavailable`."),
        .init("required_tier", .string, "The tier the route asked for, such as `pro`."),
        .init(
          "current_tier", .string, "The tier held, or `null` for no entitlement at all.",
          nullable: true),
      ]
    case .licenseStatusChanged:
      return [
        .init(
          "previous", .string,
          "The status before: `none`, `active`, `expired`, `revoked`, `machine_mismatch` or "
            + "`unverifiable`. `null` for the first evaluation of a run.", nullable: true),
        .init("current", .string, "The status now, from the same set."),
        .init(
          "tier", .string, "The tier held now, or `null` for no entitlement.", nullable: true),
        .init(
          "subscription_ends_at", .string,
          "When the subscription ends, RFC 3339 UTC, or `null` when no end is known.",
          nullable: true),
      ]
    case .licenseRefreshed:
      return [
        .init("tier", .string, "The tier the token grants."),
        .init(
          "perpetual", .boolean,
          "Whether the token says the license was bought outright rather than subscribed."),
        .init(
          "subscription_ends_at", .string,
          "When the subscription ends, RFC 3339 UTC, or `null` when no end is known.",
          nullable: true),
      ]
    case .licenseRefreshFailed:
      return [.init("reason", .string, "What the exchange failed with.")]
    case .licenseRevoked:
      return []
    case .licenseRemoved:
      return [.init("previous", .string, "The status the license held when it was removed.")]
    case .recordingStarted:
      return [
        .init("retention_days", .integer, "The retention in force; `0` means forever."),
        .init(
          "forwarding", .string, "`off`, or the syslog transport in use: `tls`, `tcp` or `udp`."
        ),
        .init("records_reads", .boolean, "Whether read-only API requests are recorded."),
      ]
    case .recordingStopped:
      return []
    case .retentionApplied:
      return [
        .init("deleted_count", .integer, "How many records the sweep removed."),
        .init("retention_days", .integer, "The retention in force."),
        .init("cutoff", .string, "Records older than this were removed, RFC 3339 UTC."),
      ]
    case .exported:
      return [
        .init("format", .string, "`csv`."),
        .init("record_count", .integer, "How many records the export holds."),
        .init("filtered", .boolean, "Whether a filter narrowed the export."),
        .init(
          "unreadable_count", .integer,
          "Matching records this version could not read (written by a newer server, of a kind "
            + "it does not know), and so left out of the file. The page and the export both "
            + "say how many."),
      ]
    case .forwardingFailed:
      return [
        .init("transport", .string, "`tls`, `tcp` or `udp`."),
        .init("reason", .string, "What the connection or write failed with."),
      ]
    case .forwardingRestored:
      return [.init("transport", .string, "`tls`, `tcp` or `udp`.")]
    case .eventsDropped:
      return [
        .init("dropped_count", .integer, "How many records were lost."),
        .init(
          "where", .string,
          "`recorder_buffer` (the database could not keep up or was unavailable) or "
            + "`forwarding_queue` (the receiver was unreachable for longer than the queue "
            + "could hold, or the transport refused a record as too large to send)."),
      ]
    case .repeatsSuppressed:
      return [
        .init(
          "repeated_kind", .string,
          "The kind of the records that were counted, such as `auth.request_blocked`."),
        .init("suppressed_count", .integer, "How many were counted rather than stored."),
        .init("first_at", .string, "When the first counted one occurred, RFC 3339 UTC."),
        .init("last_at", .string, "When the last counted one occurred, RFC 3339 UTC."),
        .init(
          "window_seconds", .integer,
          "How long one window lasts: \(Int(AuditRepeatLimiter.window))."),
      ]
    case .mcpToolCalled:
      return [
        .init(
          "tool", .string,
          "The tool's name, one the server registers, or `unknown` for a call that named "
            + "none of them. `events/poll` when the assistant was told of new messages; a poll "
            + "that found none is not recorded, here or as an `api.request`."),
        .init("mcp_client_id", .integer, "The access token's row id."),
        .init("duration_ms", .integer, "How long the call took, in milliseconds."),
        .init("result_count", .integer, "How many items the call returned."),
        .init("era", .string, "The protocol era the call was answered in: `modern` or `legacy`."),
        .init(
          "reason", .string,
          "Why a denied call was denied: `grant_missing`, `read_budget`, `image_budget`, `subscription_required`, or "
            + "one of the reasons of `mcp.send_refused`. Absent otherwise."),
      ]
    case .mcpSendRefused:
      return [
        .init("tool", .string, "The sending tool that was called."),
        .init("mcp_client_id", .integer, "The access token's row id."),
        .init(
          "reason", .string,
          "`sending_disabled`, `grant_missing`, `allowlist_required`, `chat_not_allowed`, "
            + "`unknown_chat`, `content_refused`, `rate_limited` or "
            + "`subscription_required`."),
      ]
    case .mcpClientCreated:
      return [
        .init("mcp_client_id", .integer, "The new access token's row id."),
        .init(
          "grants", .stringArray,
          "What it may do: `read`, `contacts`, `send`, `attachments`, `chats`."),
        .init(
          "expires_at", .string,
          "When it stops working, RFC 3339 UTC, or `null` for one that does not expire.",
          nullable: true),
        .init(
          "has_allowlist", .boolean,
          "Whether its sends are confined to a list of chats. The chats are never recorded."),
        .init("limits_reading", .boolean, "Whether that list confines what it may read too."),
      ]
    case .mcpClientRevoked:
      return [.init("mcp_client_id", .integer, "The revoked access token's row id.")]
    case .mcpClientGrantsChanged:
      return [
        .init("mcp_client_id", .integer, "The access token's row id."),
        .init(
          "grants", .stringArray,
          "What it may now do: `read`, `contacts`, `send`, `attachments`, `chats`."
        ),
      ]
    case .mcpClientAllowlistChanged:
      return [
        .init("mcp_client_id", .integer, "The access token's row id."),
        .init(
          "has_allowlist", .boolean,
          "Whether its sends are now confined to a list of chats. False when the list was "
            + "removed."),
        .init(
          "allowed_chat_count", .integer,
          "How many chats the list now holds, or `null` when there is no list. The chats "
            + "are never recorded.",
          nullable: true),
        .init("limits_reading", .boolean, "Whether that list confines what it may read too."),
      ]
    }
  }
}
