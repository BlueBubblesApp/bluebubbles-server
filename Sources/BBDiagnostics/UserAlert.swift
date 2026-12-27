//  UserAlert
//  A notification a person actually sees. Deliberately separate from logging.
//
//  Two systems: swift-log never produces a user-visible item, and alerts are raised
//  explicitly. Coupling the two turns every internal error into a user-facing notification
//  carrying nothing but a string.
//
//  See `docs/agents/architecture.md`.

import BBCore
import Foundation

/// Structured debugging payload attached to an alert, revealed on demand in the UI.
///
/// This is what turns "something went wrong" into something a maintainer can act on without
/// asking the reporter to reproduce it.
package struct Diagnostics: Sendable {
  /// Stable machine code, such as `"helper.not_connected"`. Searchable across issues.
  package let code: String?
  package let domain: String?
  package let underlyingDescription: String?
  /// Symbolicated call stack captured at raise time.
  package let stackTrace: [String]?
  /// Typed context. `.secret` values render redacted everywhere, including exports.
  package let context: [String: DiagnosticValue]
  /// Recent log lines from the raising source, so the alert carries its own surroundings.
  package let logExcerpt: [String]?

  package init(
    code: String? = nil,
    domain: Subsystem? = nil,
    underlyingDescription: String? = nil,
    stackTrace: [String]? = nil,
    context: [String: DiagnosticValue] = [:],
    logExcerpt: [String]? = nil
  ) {
    self.code = code
    self.domain = domain?.rawValue
    // REDACTED HERE, not at each call site, because this field is the one nobody thinks
    // about: it is almost always `String(describing: error)`, and what that contains is
    // decided by whoever wrote the error rather than by the person raising the alert. A
    // `URLError` puts `NSErrorFailingURLKey=<the whole URL>` in it, query string included,
    // and `redactedReport()` prints this verbatim into the bundle people paste into chat
    // and issue trackers. The webhook alert redacted the URL in its body and its context
    // and then handed the raw one over in this field.
    //
    // Central rather than per-caller for the same reason `Redaction` exists at all: a rule
    // every raise site has to remember is one that holds until somebody adds a raise site.
    self.underlyingDescription = underlyingDescription.map(Redaction.urls(in:))
    self.stackTrace = stackTrace
    self.context = context
    self.logExcerpt = logExcerpt
  }

  /// The paste-ready bundle behind the UI's "Copy Diagnostic Report" button: the artifact
  /// users assemble by hand for Discord and GitHub issues.
  ///
  /// Never contains a `.secret` value; redaction happens at the `DiagnosticValue` level so
  /// it cannot be forgotten here.
  package func redactedReport() -> String {
    var lines: [String] = []
    if let code { lines.append("code: \(code)") }
    if let domain { lines.append("domain: \(domain)") }
    if let underlyingDescription { lines.append("underlying: \(underlyingDescription)") }
    if !context.isEmpty {
      lines.append("context:")
      for key in context.keys.sorted() {
        lines.append("  \(key): \(context[key]!.redactedDescription)")
      }
    }
    if let stackTrace, !stackTrace.isEmpty {
      lines.append("stack:")
      lines.append(contentsOf: stackTrace.map { "  \($0)" })
    }
    if let logExcerpt, !logExcerpt.isEmpty {
      lines.append("log:")
      lines.append(contentsOf: logExcerpt.map { "  \($0)" })
    }
    return lines.joined(separator: "\n")
  }
}

/// Where an alert's "open …" remedy lands.
///
/// An enum rather than a free string. A string would be written by whoever raises the
/// alert, in a different module, and a new spelling would compile, render a button, and land
/// on the wrong page. Every case here is a page the app has, and the app's routing switch is
/// exhaustive.
package enum AlertDestination: String, Sendable, Equatable, CaseIterable {
  /// The settings window, on its first tab.
  case settings
  case security
  case features
  case permissions
  /// The API & Webhooks page.
  case webhooks
  /// Firebase setup.
  case push
  /// The MCP Server's page, by its sidebar name.
  case mcpServer

  /// What the remedy button says it opens.
  package var label: String {
    switch self {
    case .settings: "Settings"
    case .security: "Security"
    case .features: "Features"
    case .permissions: "Permissions"
    case .webhooks: "Webhooks"
    case .push: "Firebase"
    case .mcpServer: "Agent & MCP"
    }
  }
}

/// Something the alert offers to do about itself, so the remedy travels with the problem.
package enum AlertAction: Sendable, Hashable {
  case openSettings(AlertDestination)
  case openLogs
  case retry(service: String)
  case openURL(URL)
  case relaunch
  /// Stop and start the server in place: no app relaunch.
  ///
  /// Distinct from `.relaunch`, which restarts the whole application. Some settings are read
  /// once while the server is being assembled and configure objects built before any service
  /// exists; a service restart cannot pick those up, but a server restart rebuilds them.
  case restartServer
  /// Offered on a rate-limit block so an accidental lockout is one click to undo,
  /// rather than a hunt through settings. See `docs/AUTH.md`.
  case unblock(address: String)
  /// Opens the page where an external program can be installed or updated.
  ///
  /// Carries the TOOL's id rather than a service's, because the thing needing attention is
  /// the program: which integration page it is reached from is the app's business, and more
  /// than one may declare the same tool.
  case installTool(id: String)
  /// Brings the app's updater forward for a release it has already found.
  ///
  /// Raised only by the app, which owns Sparkle; a headless server has nothing to bring
  /// forward and never raises it. The button opens Sparkle's own window (release notes,
  /// Install, Remind Me Later, Skip), so the decision is still made there, with the notes
  /// in view, rather than on a one-line notice.
  case installUpdate

  /// Stable identifier for `?fields=extended`, so a client can recognize an action without
  /// parsing a Swift description that changes whenever a case gains a payload.
  ///
  /// Switched exhaustively with no `default`: a new case must be named here rather than
  /// silently reaching the wire as something unrecognizable.
  package var wireName: String {
    switch self {
    case .openSettings: "open-settings"
    case .openLogs: "open-logs"
    case .retry: "retry"
    case .openURL: "open-url"
    case .relaunch: "relaunch"
    case .restartServer: "restart-server"
    case .unblock: "unblock"
    case .installTool: "install-tool"
    case .installUpdate: "install-update"
    }
  }
}

package struct UserAlert: Identifiable, Sendable {
  /// Internal identity: stable, collision-free, and what SwiftUI lists and the dedupe index
  /// key on. NOT what goes on the wire; see `sequence`.
  package let id: UUID
  /// The identifier CLIENTS see, on both `/api/v1/server/alert` and `/api/v2/server/alert`.
  ///
  /// An integer because the reference's `alert.id` is an autoincrement primary key, and a
  /// client doing `parseInt(id)` on a UUID gets NaN. Assigned by `AlertCenter` on raise:
  /// 0 means "not yet raised", which is the state of an alert a caller has built and not
  /// handed over.
  ///
  /// Deliberately the same value in v1 and v2: the two versions describe the same alert, and
  /// a client cross-referencing them must not have to translate between two identity
  /// schemes.
  ///
  /// With an `AlertStoring` attached this is the stored row's autoincrement id (the same
  /// thing the reference's `alert.id` is) so it keeps counting up across restarts and a
  /// client's stale id never addresses a different alert. Without one it restarts at 1 with
  /// the process, which is all an in-memory center can offer.
  package internal(set) var sequence: Int = 0
  package let severity: Severity
  /// Short and human: "Cloudflare tunnel disconnected". Not a code, not a stack frame.
  package let title: String
  /// One or two actionable sentences.
  package let body: String
  package let source: Subsystem
  package let createdAt: Date
  package var readAt: Date?

  package let diagnostics: Diagnostics?
  package let actions: [AlertAction]

  /// Whether this alert is still true after a restart.
  ///
  /// A durable alert states a FACT: a Keychain that would not unlock, a permission the user
  /// revoked, a downloaded binary whose signature did not match. Restarting the server does
  /// not make any of those untrue, so it comes back unread.
  ///
  /// A transient one describes a LIVE CONDITION: no helper connected, the tunnel is down,
  /// this port is already in use. Those are re-derived the moment the server starts again,
  /// so presenting the old one as current would show a problem that may well have cleared.
  /// Transient alerts are still stored, because their history and occurrence counts are
  /// worth having; they are just restored already-read rather than clamoring.
  package var isDurable: Bool = true

  /// Repeated raises sharing a key coalesce instead of spamming. A flapping proxy becomes
  /// one row reading "occurred 47 times" rather than 47 rows.
  package let dedupeKey: AlertKey?
  package var occurrenceCount: Int
  package var lastOccurredAt: Date

  package init(
    id: UUID = UUID(),
    severity: Severity,
    title: String,
    body: String,
    source: Subsystem,
    createdAt: Date = Date(),
    diagnostics: Diagnostics? = nil,
    actions: [AlertAction] = [],
    dedupeKey: AlertKey? = nil,
    isDurable: Bool = true
  ) {
    self.isDurable = isDurable
    self.id = id
    self.severity = severity
    self.title = title
    self.body = body
    self.source = source
    self.createdAt = createdAt
    self.diagnostics = diagnostics
    self.actions = actions
    self.dedupeKey = dedupeKey
    self.occurrenceCount = 1
    self.lastOccurredAt = createdAt
  }

  /// What storage keeps about an alert besides what it says: its place in the sequence, how
  /// often and how lately it recurred, and when it was read.
  package struct History: Sendable, Equatable {
    package let sequence: Int
    package let lastOccurredAt: Date
    package let occurrenceCount: Int
    package let readAt: Date?

    package init(sequence: Int, lastOccurredAt: Date, occurrenceCount: Int, readAt: Date?) {
      self.sequence = sequence
      self.lastOccurredAt = lastOccurredAt
      self.occurrenceCount = occurrenceCount
      self.readAt = readAt
    }
  }

  /// This alert as storage rebuilds it: its text, with `history`, and without its actions.
  ///
  /// The only way to set `sequence` from outside this module, and deliberately narrow:
  /// `internal(set)` exists so nothing but the alert center invents a sequence number, and
  /// a store is not inventing one: it is handing back the number the row already has.
  ///
  /// `actions` are dropped. An action is a live instruction into a running server ("open
  /// Settings", "restart"), so the set stored a week ago belongs to a process that no longer
  /// exists; a restored alert carries its text and its history, not its buttons.
  package func restored(with history: History) -> UserAlert {
    var alert = UserAlert(
      id: id, severity: severity, title: title, body: body, source: source,
      createdAt: createdAt, diagnostics: diagnostics, actions: [],
      dedupeKey: dedupeKey, isDurable: isDurable
    )
    alert.sequence = history.sequence
    alert.occurrenceCount = history.occurrenceCount
    alert.lastOccurredAt = history.lastOccurredAt
    alert.readAt = history.readAt
    return alert
  }

  /// Legacy wire shape for `GET /api/v1/server/alert`, which returns
  /// `{id, type, value, isRead, created, updated}`.
  ///
  /// The default response keeps exactly those keys with no additions: the compatibility
  /// contract puts a strict client parser ahead of convenience. Structured fields are
  /// served only when a client asks via `?fields=extended`.
  package var legacyValue: String { "\(title): \(body)" }

  /// The `type` string a Node server would have written.
  ///
  /// Node only ever creates alerts with `"error"`, `"warn"` or `"info"`, and clients
  /// string-match those values. `Severity` has five cases, so two of them have to fold:
  /// `.warning` spells itself `"warn"`, NOT `"warning"`, which is what the raw value gives
  /// and what no client recognizes, and `.critical` reports as `"error"`, since a client
  /// that hides unknown types would otherwise drop the most severe alerts the server can
  /// raise.
  ///
  /// `.success` passes through: the `alert` entity documents it as a legal value even
  /// though `Server().log` never produces one.
  package var legacyType: String {
    switch severity {
    case .info: "info"
    case .success: "success"
    case .warning: "warn"
    case .error, .critical: "error"
    }
  }

  /// `updated` on the Node row, which TypeORM stamps on every write.
  ///
  /// The only write after creation is the read stamp and the dedupe bump, so the newest of
  /// those is the equivalent. `created` when neither has happened, matching a row that has
  /// never been touched.
  package var lastUpdatedAt: Date {
    max(lastOccurredAt, readAt ?? createdAt)
  }
}

extension UserAlert {
  /// The alert a `BBError` raises: its own title, body, severity, context and dedupe key.
  ///
  /// A value-level derivation rather than only a step inside `AlertCenter.raise(_:actions:)`,
  /// so anything else that receives a raised error (a test's capturing `AlertRaising`) sees
  /// the same alert the drawer would.
  package init(_ error: any BBError, actions: [AlertAction] = []) {
    self.init(
      severity: error.severity,
      title: error.title,
      body: error.body,
      source: error.domain,
      diagnostics: Diagnostics(
        code: error.code,
        domain: error.domain,
        underlyingDescription: String(describing: error),
        stackTrace: Thread.callStackSymbols,
        context: error.context
      ),
      actions: actions,
      dedupeKey: error.dedupeKey
    )
  }
}

/// Raising is always explicit. There is no path from `logger.error(...)` to a `UserAlert`.
package protocol AlertRaising: Sendable {
  func raise(_ alert: UserAlert) async
  func raise(_ error: any BBError, actions: [AlertAction]) async
  /// Withdraws every alert whose dedupe key starts with `prefix`, for a condition that has
  /// cleared. A raiser that can tell its problem is over says so, or the drawer keeps
  /// telling the person to fix something that is already fixed.
  func dismiss(dedupeKeyPrefix prefix: AlertKey) async
}
