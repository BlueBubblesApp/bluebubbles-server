//  InterfaceError
//  What the interfaces layer throws, in its own vocabulary.
//
//  This file deliberately does NOT import BBHTTPAPI, and that is the whole point of it.
//
//  The interfaces layer exists so that one implementation serves the HTTP routes, the socket
//  and the SwiftUI app: that sharing is what makes a parallel IPC channel layer unnecessary.
//  Throwing `BadRequest`, `NotFound` or `ServiceUnavailable` from here would undo that:
//  those types carry an HTTP status code and build a response envelope, leaving the layer
//  transport-neutral in its signatures and transport-coupled in its failure mode. `AppModel`
//  is an in-process caller with no HTTP anywhere near it, and has no use for a 400 or an
//  envelope.
//
//  These cases are the ones the layer actually distinguishes. The mapping onto status codes is
//  one file away in `InterfaceError+HTTP.swift`, which is the only place that knows this
//  vocabulary has an HTTP spelling at all.
//
//  See `docs/agents/architecture.md`.

import BBCore
import Foundation

/// A failure raised by the interfaces layer, described in domain terms.
package enum InterfaceError: BBError, Equatable {

  /// The caller asked for something malformed or self-contradictory. Their mistake to fix.
  case invalidRequest(String)

  /// The thing named does not exist.
  case notFound(String)

  /// A dependency this server needs is configured but not usable right now: chiefly a
  /// `chat.db` it cannot read. Distinct from `invalidRequest`: nothing the caller sent is
  /// wrong, and nothing they change will help.
  case unavailable(String)

  /// `unavailable`'s sentence when the message database cannot be read: what a person can do
  /// about it, which is the one thing that fixes it.
  package static let chatDatabaseUnreadable =
    "the iMessage database is not readable; grant this server Full Disk Access"

  /// Messages was asked and did not do it. The backend's own sentence travels in the payload.
  case messagesFailed(String)

  /// Messages was asked, and nothing says whether it did it: no answer in time, a helper that
  /// went away first, or a chat it accepted and the database does not show.
  ///
  /// The same 500 `iMessage Error` on the wire as `messagesFailed`, so no client sees a
  /// difference. It exists for a caller that would otherwise try again: after a refusal that
  /// is safe, and after this it can send the same thing twice.
  case messagesUnconfirmed(String)

  /// What was asked needs something Messages on THIS Mac does not have: a selector this
  /// macOS lacks, a method the helper has not been written for, a helper from another build.
  ///
  /// The same 500 `iMessage Error` on the wire as `messagesFailed`, so no client sees a
  /// difference. It exists for the readers that are not clients, the app and the log, which
  /// were told "Messages refused" for something no retry will change.
  case messagesUnsupported(String)

  /// The operation needs the injected helper and no helper is connected.
  ///
  /// Carries the feature name rather than baking it into the message, because the message is
  /// a fixed string some clients match on; see the HTTP mapping.
  case helperUnavailable(feature: String)

  /// A capability this server does not have, explained in its own words.
  ///
  /// Distinct from `helperUnavailable`, whose message is a FIXED string some clients match
  /// on and which therefore cannot carry a bespoke explanation. Group-chat creation is the
  /// case that needs this: it can be satisfied by the Private API or by a user-installed
  /// Shortcut, so "no helper is connected" is not the whole story.
  case capabilityUnavailable(String, feature: String)

  /// An integration, setting or feature flag the operator switched off, asked for anyway.
  ///
  /// Distinct from `unavailable`, which is 503 and means "configured, but not usable right
  /// now", a chat.db that will not open. This is a decision somebody made, it is not going
  /// to resolve on its own, and the remedy is a switch. It answers 403: the route exists and
  /// the caller is not allowed to use it, which is a different thing from a path that is not
  /// there.
  ///
  /// `service` is the integration's manifest identifier, and it reaches the wire as
  /// `data.service`. It is nil for a SETTING or a FLAG (see `SettingsProviding.requireOn`),
  /// whose refusal names its key in the sentence and has never carried a `data`.
  case serviceDisabled(String, service: String?)
  /// Something this Mac, or a service on it, will not do for this request, with a stable
  /// word saying why: the Genmoji refusals (`GenmojiSupport.reason`).
  ///
  /// A 400 rather than a 503, though some of these resolve on their own (Apple Intelligence
  /// finishing its download). A 5xx is what a tunnel or proxy in front of this server sends
  /// when the SERVER is unreachable, and a 503 is what retry policies retry by default, which
  /// for a generation means running a model again unasked. `reason` reaches the wire as
  /// `data.reason`, so a client branches on a word rather than on the sentence.
  case declined(String, reason: String)

  // MARK: - BBError

  package var code: String {
    switch self {
    case .invalidRequest: "interface.invalid_request"
    case .notFound: "interface.not_found"
    case .unavailable: "interface.unavailable"
    case .messagesFailed: "interface.messages_failed"
    case .messagesUnconfirmed: "interface.messages_unconfirmed"
    case .messagesUnsupported: "interface.messages_unsupported"
    case .capabilityUnavailable: "interface.capability_unavailable"
    case .serviceDisabled: "interface.service_disabled"
    case .helperUnavailable: "interface.helper_unavailable"
    case .declined: "interface.declined"
    }
  }

  package var domain: Subsystem { .interfaces }

  package var title: String {
    switch self {
    case .invalidRequest: "That request could not be understood"
    case .notFound: "Not found"
    case .unavailable: "Something this needs is unavailable"
    case .messagesFailed, .helperUnavailable, .capabilityUnavailable:
      "Messages could not do that"
    case .messagesUnconfirmed: "Messages did not confirm that"
    case .messagesUnsupported: "Messages on this Mac cannot do that"
    case .serviceDisabled: "That is switched off on this server"
    case .declined: "That cannot be done on this Mac right now"
    }
  }

  package var body: String {
    switch self {
    case .invalidRequest(let detail): detail
    case .notFound(let detail): detail
    case .unavailable(let detail): detail
    case .messagesFailed(let detail): detail
    case .messagesUnconfirmed(let detail): detail
    case .messagesUnsupported(let detail): detail
    case .capabilityUnavailable(let detail, _): detail
    case .serviceDisabled(let detail, _): detail
    case .declined(let detail, _): detail
    case .helperUnavailable(let feature):
      "\(feature) needs the Private API, and no helper is connected."
    }
  }
}

extension InterfaceError {

  /// Whether an operation that threw `error` may have been carried out all the same, so that
  /// doing it again could do it twice.
  ///
  /// An error written for a reader is a decision somebody made, and the ones that could not
  /// tell say so. Anything else is one nobody foresaw: the caller went away, or a read failed
  /// after Messages had accepted the send. It counts as unknown, because taking a send for
  /// refused when it was not is the mistake that cannot be undone.
  package static func leavesOutcomeUnknown(_ error: any Error) -> Bool {
    switch error {
    case InterfaceError.messagesUnconfirmed, is TimedOut: true
    case is any BBError: false
    default: true
    }
  }
}
