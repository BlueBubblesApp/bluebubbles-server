//  MessagesBackedInterface
//  The two things every interface that talks to Messages has to get right, in one place.
//
//  An interface that reaches Messages (through the injected helper, or through AppleScript)
//  has to answer two questions:
//
//    1. **What if no helper is connected?** One refusal, `InterfaceError.helperUnavailable`,
//       rather than a copy per interface.
//    2. **What if the backend refuses?** AppleScript throws `MessageSendError` and the
//       helper throws `PrivateAPIError`; left alone, both fall through to the renderer's
//       fallback and reach clients as a generic 500 `Server Error`, indistinguishable from
//       the server itself having broken.
//
//  Both answers live here, and the helper is held by `MessagesDoor`, which hands it out only
//  INSIDE `withMessages(for:_:)`. That is the point of the type rather than a convenience:
//  the helper is a `private` property of the door, so a call that reaches it without the
//  translation does not compile. A scan over the source can be defeated by binding the
//  helper to a local before the wrapper; the compiler cannot.
//
//  Note what this file does NOT import: nothing from BBHTTPAPI. It speaks `InterfaceError`,
//  the layer's own vocabulary, and the mapping onto a status code lives one file away in
//  `InterfaceError+HTTP.swift`. That is what lets the SwiftUI app call these methods and get
//  back an error it can switch on rather than an HTTP envelope it has no use for.

import BBAppleScript
import BBCore
import BBLicenseModel
import BBPrivateAPICatalog
import BBPrivateAPIContract
import BBShortcuts
import Foundation
import Logging

/// The helper, reachable only through the wrapper that translates what it throws.
///
/// The helper is `private` here and nowhere else holds it, so every call an interface makes
/// on it is written inside `withMessages(for:_:)`. What can be asked WITHOUT the wrapper is
/// what cannot fail: whether one is attached, whether a host is registered, and what it
/// reported when it did. None of those reach Messages.
struct MessagesDoor<Helper: Sendable>: Sendable {
  private let helper: Helper?
  /// The connection half of the same helper, when it has one, for the questions above.
  /// Derived rather than passed, so an interface cannot hand in a different object.
  private let connection: (any PrivateAPIConnection)?
  private let logger: Logger

  init(_ helper: Helper?, logger: Logger) {
    self.helper = helper
    self.connection = helper.flatMap { $0 as? any PrivateAPIConnection }
    self.logger = logger
  }

  /// Whether a helper was handed to this interface at all. Not whether it is registered:
  /// see `isConnected(to:)`.
  var isAttached: Bool { helper != nil }

  /// Whether `host`'s helper is registered. False with no helper.
  func isConnected(to host: HelperHost) async -> Bool {
    await connection?.isConnected(to: host) ?? false
  }

  /// What the Messages helper reported for `capability` when it registered, or nil when no
  /// helper has reported or the capability is not one it checks.
  ///
  /// Every capability gate reads this before the catalog's version table
  /// (`PrivateAPICapability.isAvailable`): a report is a measurement of the Messages that will
  /// run the request, and a version number is only a prediction of it.
  func reported(_ capability: PrivateAPICapability) async -> Bool? {
    guard let fact = capability.helperFact, let connection else { return nil }
    return await connection.reportedCapabilities(of: .messages)?[fact]
  }

  /// The refusal clients expect when no helper is attached, without handing the helper out.
  ///
  /// For an operation that validates its request after deciding it needs the helper: the
  /// order of the refusals is part of what a client sees, so the check is made where the
  /// operation always made it, and the call itself goes through `withMessages`.
  ///
  /// The feature name travels as a value rather than baked into a sentence, because the HTTP
  /// projection of this case sends a FIXED message that some clients match on and carries the
  /// feature in the log instead. Appending to the string would break the match.
  func requireHelper(for feature: String) throws {
    guard helper != nil else { throw InterfaceError.helperUnavailable(feature: feature) }
  }

  /// Runs `body` against the helper, reporting a failure as `InterfaceError`.
  ///
  /// The only way to reach the helper. A missing one is `.helperUnavailable`, and a refusal
  /// is translated by `throughMessages(operation:_:)`.
  ///
  /// **Never return the helper from `body`.** It would compile, and it would be the
  /// unwrapped call this type exists to prevent; `FailureTranslationCoverageTests` refuses
  /// the shape.
  func withMessages<T>(
    for feature: String, operation name: String, _ body: (Helper) async throws -> T
  ) async throws -> T {
    guard let helper else { throw InterfaceError.helperUnavailable(feature: feature) }
    return try await throughMessages(operation: name) { try await body(helper) }
  }

  /// Runs an operation against Messages, reporting a failure as `InterfaceError`.
  ///
  /// For the AppleScript backend, which has no helper to hand out, and for the translation
  /// `withMessages` applies. Neither backend produces a usable error on its own (see the
  /// file header) and the projection of `.messagesFailed` is the 500 `iMessage Error` clients
  /// read for a failed send.
  ///
  /// An error ALREADY in this vocabulary passes through untouched, and that exemption is the
  /// important half. Two things rely on it: the `.invalidRequest` these interfaces raise for a
  /// malformed request, which must stay a 400 rather than becoming a 500 that blames the
  /// server for the caller's mistake; and `.helperUnavailable`, whose fixed message and
  /// feature payload re-wrapping would discard.
  func throughMessages<T>(
    operation name: String, _ operation: () async throws -> T
  ) async throws -> T {
    do {
      return try await operation()
    } catch let error as InterfaceError {
      // Already in the layer's own vocabulary, and more specific than anything this could
      // produce. Passed through untouched, and logged at debug: it is the caller's mistake,
      // and unlogged it would be invisible.
      logger.debug(
        "An operation through Messages was refused",
        metadata: [
          "operation": .string(name),
          "error": .string(Redaction.identifiers(in: String(describing: error))),
        ])
      throw error
    } catch let refused as SubscriptionRequired {
      // A paid operation called from inside another: a refusal with a remedy of its own, which
      // "Messages refused" would hide. Every entrance knows what to do with it.
      throw refused
    } catch is CancellationError {
      // The caller went away (a client hung up, a service stopped). Nothing failed, nothing
      // is worth an error line, and re-wrapping it as `messagesFailed` turned a disconnect
      // into "Messages refused" on the way to nobody.
      throw CancellationError()
    } catch let error as PrivateAPIError where error.isCallerError {
      // The helper found what the request names does not exist, or cannot be done as asked
      // (`notFound`, `invalidRequest`). The same 500 `iMessage Error` a refusal is, because
      // that is what a v1 client has always been sent for it; distinct only here, where it
      // is not retried and not logged as Messages failing.
      logger.info(
        "An operation through Messages was refused for what it asked",
        metadata: [
          "operation": .string(name),
          "error": .string(Redaction.identifiers(in: String(describing: error))),
        ])
      throw InterfaceError.messagesFailed(DiagnosticText.sentence(for: error))
    } catch let error as PrivateAPIError where !error.isTransient {
      // Something this Mac's Messages does not have. A warning, not an error: it is a fact
      // about the install that the same request will meet every time, not a failure.
      logger.warning(
        "An operation through Messages is not available here",
        metadata: [
          "operation": .string(name),
          "error": .string(Redaction.identifiers(in: String(describing: error))),
        ])
      throw InterfaceError.messagesUnsupported(DiagnosticText.sentence(for: error))
    } catch {
      // Logged with the full description before the translation narrows it: which backend
      // refused is in the error's own type, and that is the half the client never sees.
      logger.error(
        "An operation through Messages failed",
        metadata: [
          "operation": .string(name),
          "error": .string(Redaction.identifiers(in: String(describing: error))),
        ])
      let sentence = DiagnosticText.sentence(for: error)
      throw Self.leavesOutcomeUnknown(error)
        ? InterfaceError.messagesUnconfirmed(sentence) : InterfaceError.messagesFailed(sentence)
    }
  }

  /// Whether a backend's failure is a missing answer rather than a refusal. Each backend has
  /// its own word for it, and this is the last place that sees them.
  private static func leavesOutcomeUnknown(_ error: any Error) -> Bool {
    switch error {
    case let error as PrivateAPIError: error.leavesOutcomeUnknown
    case MessageSendError.timedOut, AppleScriptError.timedOut, ShortcutsError.timedOut: true
    default: error is TimedOut
    }
  }
}

/// An interface whose operations are carried out by Messages rather than by this server.
///
/// Deliberately NOT a capability protocol in the `HandlerCapabilities` sense: nothing is
/// injected through it. It is shared implementation for the interfaces layer, and it is
/// internal because the behavior it supplies is a detail of how this layer reports failure,
/// not part of what it offers callers.
protocol MessagesBackedInterface: Sendable {
  /// The slice of the helper contract THIS interface uses, as a composition of roles from
  /// `BBPrivateAPIContract`.
  ///
  /// An associated type rather than `any PrivateAPI`, so each conformer states the roles it
  /// actually calls and a test can hand it a double built for those alone. Every conformer
  /// is still satisfied by a real `any PrivateAPI`: the composed protocol refines all
  /// sixteen roles, and an existential upcasts to anything it refines, so the composition
  /// root passes the same client it always did.
  associatedtype Helper: Sendable
  /// The helper, behind its door. The only stored reference an interface has to it.
  var door: MessagesDoor<Helper> { get }
}

extension MessagesBackedInterface {

  /// `MessagesDoor.requireHelper(for:)`.
  func requireHelper(for feature: String) throws {
    try door.requireHelper(for: feature)
  }

  /// `MessagesDoor.withMessages(for:operation:_:)`.
  ///
  /// `operation` defaults to `#function`, which Swift evaluates at the CALL SITE, so every
  /// log line names the interface method that was running (`sendText(_:)`,
  /// `markRead(guid:)`) without any caller having to say so.
  func withMessages<T>(
    for feature: String, operation name: String = #function,
    _ body: (Helper) async throws -> T
  ) async throws -> T {
    try await door.withMessages(for: feature, operation: name, body)
  }

  /// `MessagesDoor.throughMessages(operation:_:)`, for a backend with no helper to hand out.
  func throughMessages<T>(
    operation name: String = #function, _ operation: () async throws -> T
  ) async throws -> T {
    try await door.throughMessages(operation: name, operation)
  }
}
