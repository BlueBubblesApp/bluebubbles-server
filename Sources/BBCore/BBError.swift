//  BBError
//  The root error protocol: a code to search for, a subsystem, and a sentence a person can
//  read, so that every failure can be reported the same way.
//
//  Whether a person is TOLD is not a property of the error. It is the raise site's decision,
//  made by calling `AlertCenter.raise`; an error that nobody raises is logged or answered and
//  never interrupts anyone. See `.claude/docs/architecture.md`; Diagnostics: logs are not
//  notifications, and `.claude/docs/decisions/architecture.md`, "An alert is raised, not declared".

import Foundation

/// Severity of a condition, shared by the logging and alerting paths.
package enum Severity: String, Codable, Sendable, CaseIterable, Comparable {
  case info
  case success
  case warning
  case error
  case critical

  private var rank: Int {
    switch self {
    case .info: 0
    case .success: 1
    case .warning: 2
    case .error: 3
    case .critical: 4
    }
  }

  package static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rank < rhs.rank }
}

/// A typed value attached to an error or alert for debugging.
///
/// `.secret` exists so redaction is structural rather than a thing each call site has to
/// remember. Anything sourced from a setting marked `isSecret` is wrapped in it, and it
/// renders as `••••` in the UI, in API responses, and in exported diagnostic reports.
package enum DiagnosticValue: Sendable, Equatable {
  case string(String)
  case int(Int)
  case double(Double)
  case bool(Bool)
  case secret

  package var redactedDescription: String {
    switch self {
    case .string(let value): value
    case .int(let value): String(value)
    case .double(let value): String(value)
    case .bool(let value): String(value)
    case .secret: "••••"
    }
  }
}

/// Errors that opt into structured handling.
///
/// Conformance does not imply the user ever sees it. Surfacing is always an explicit
/// `AlertCenter.raise(_:)` call, never a consequence of `logger.error(...)`; where the error's
/// own sentence is what a person should read, it is raised as itself and `severity` and
/// `dedupeKey` say how its alert is filed.
package protocol BBError: Error, Sendable {
  /// Stable machine-readable identifier, such as `"helper.not_connected"`.
  /// Stable across releases so it can be searched, filtered, and referenced in issues.
  var code: String { get }

  /// Subsystem this originated in, such as `.privateAPI`. Also the source of the alert the
  /// error is raised as.
  var domain: Subsystem { get }

  /// How serious the alert is, when this error is raised as one.
  var severity: Severity { get }

  /// Short human title, used when this is surfaced. Not a stack trace, not a code.
  var title: String { get }

  /// One or two sentences a non-developer can act on.
  var body: String { get }

  /// Structured context. Secrets belong here as `.secret`, never as `.string`.
  var context: [String: DiagnosticValue] { get }

  /// What repeated raises coalesce on in the notification drawer. The `code` by default, so a
  /// recurring failure is one row; an error about one SUBJECT among many names it, so two
  /// subjects are two rows rather than the second folded into an alert naming the first.
  var dedupeKey: AlertKey { get }
}

extension BBError {
  package var severity: Severity { .error }
  package var context: [String: DiagnosticValue] { [:] }
  package var dedupeKey: AlertKey { .code(code) }
}

package enum DiagnosticText {
  /// The most human-readable sentence an arbitrary error can offer.
  ///
  /// Four steps, in order of how much thought went into the wording:
  ///
  ///   1. **`BBError.body`.** The protocol requires it to be a sentence a non-developer can
  ///      act on, so it beats anything that could be inferred. Skipped when empty: an error
  ///      that adopted the protocol and left the sentence blank should fall through rather
  ///      than hand a caller "".
  ///   2. **`LocalizedError.errorDescription`**, for types that wrote an explanation without
  ///      adopting `BBError`. Measured: this catches nothing from Foundation (`URLError`,
  ///      `CocoaError`, `DecodingError` and a bare `NSError` all fail the cast) so it is
  ///      exactly the types we wrote.
  ///   3. **`localizedDescription`, unless Foundation synthesized it.** This is the step that
  ///      matters for Foundation's own errors, which reach step 4 as a dump otherwise:
  ///      `CocoaError(.fileNoSuchFile)` says "The file doesn't exist." here and
  ///      `Error Domain=NSCocoaErrorDomain Code=4 …` there, and a `DecodingError` says "The
  ///      data couldn't be read because it isn't in the correct format." against three lines
  ///      of debug description.
  ///   4. **`String(describing:)`.** Last, because on an enum it renders the CASE:
  ///      `scriptFailed(number: -1728, …)`, escaped quotes and all, which reads to a reader
  ///      like a crash rather than like the clear explanation it contains. It is still the
  ///      best answer for our own plain enums, which carry their values in the case.
  ///
  /// In BBCore rather than the HTTP layer because "what does this error say" is not a
  /// transport question: `ErrorRenderer.message(for:)` and the interfaces layer both answer
  /// it, and two rules for one question would drift.
  package static func sentence(for error: any Error) -> String {
    if let bbError = error as? any BBError, !bbError.body.isEmpty { return bbError.body }
    if let localized = (error as? any LocalizedError)?.errorDescription { return localized }
    let described = (error as NSError).localizedDescription
    if !described.isEmpty, !isSynthesizedDescription(described, for: error) { return described }
    return String(describing: error)
  }

  /// Whether `localizedDescription` is Foundation's placeholder rather than a real message.
  ///
  /// Foundation synthesizes `"<sentence> (<domain> error <code>.)"` for any error whose domain
  /// supplies no message of its own, which says strictly less than the value's own structure:
  /// "The operation couldn't be completed. (BBSettings.PasswordPolicy.Rejection error 0.)"
  /// against `tooPredictable(bits: 34.2, minimum: 60.0)`.
  ///
  /// Detected by the interpolated DOMAIN and CODE rather than by matching the English
  /// sentence. Foundation localizes that sentence, so a string match fails on a Mac that is
  /// not running in English and quietly starts showing the placeholder: the domain and the
  /// code are interpolated in every language. Verified against `URLError`, `CocoaError`,
  /// `DecodingError`, a bare `NSError`, an `NSError` carrying `NSLocalizedDescriptionKey`,
  /// and a plain Swift enum; see `DiagnosticTextTests`.
  private static func isSynthesizedDescription(
    _ description: String, for error: any Error
  ) -> Bool {
    let nsError = error as NSError
    return description.contains("(\(nsError.domain) error \(nsError.code)")
  }
}
