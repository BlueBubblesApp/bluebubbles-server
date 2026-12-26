//  InterfaceError+HTTP
//  The one place that knows the interfaces layer's failures have an HTTP spelling.
//
//  `InterfaceError` is defined without importing BBHTTPAPI so the layer that throws it stays
//  transport-neutral. This file supplies the translation, and it lives beside the handlers
//  because that is the boundary the translation belongs to: everything above here speaks HTTP,
//  everything below speaks the domain.
//
//  Conforming to `HTTPError` rather than mapping in `ErrorRenderer` is deliberate. The renderer
//  already matches `HTTPError` first and uses its status verbatim, so this reuses the existing
//  path instead of adding a second one, and it keeps the status decision next to the case it
//  belongs to rather than in a switch somewhere else.
//
//  **The pairings are the client contract, not preferences.** Two look wrong and are not:
//  404 reports "Database Error", and a Messages refusal is a 500 rather than a 4xx. Both are
//  what the reference server sends and what clients have branched on for years. See
//  `Sources/BBHTTPAPI/HTTPErrors.swift`.

import BBCore
import BBHTTPAPI
import BBInterfaces
import BBSerialization
import Foundation

extension InterfaceError: HTTPError {

  package var status: Int {
    switch self {
    case .invalidRequest, .declined: 400
    case .notFound: 404
    case .unavailable: 503
    // 500, however much more correct a 4xx would be. This is the response clients read for
    // a failed send and the shape they depend on most.
    case .messagesFailed, .messagesUnconfirmed, .messagesUnsupported, .helperUnavailable,
      .capabilityUnavailable:
      500
    // 403: the route exists and the caller may not use it, which is not a 404. Not 503
    // either: that says "try later", and this will not resolve until somebody flips a
    // switch. The reference has no notion of a disabled service, so there is no shipped
    // response to diverge from here.
    case .serviceDisabled: 403
    }
  }

  package var errorType: ErrorType {
    switch self {
    case .invalidRequest, .declined: .validationError
    // Not `.notFound`: the reference pairs 404 with "Database Error". Odd, but shipped.
    case .notFound: .databaseError
    case .unavailable: .serverError
    case .messagesFailed, .messagesUnconfirmed, .messagesUnsupported, .helperUnavailable,
      .capabilityUnavailable:
      .iMessageError
    // Matching `Forbidden`, so a switched-off integration, setting or flag is one shape on
    // the wire: the FaceTime and FindMy gates answered as `Forbidden` and still do, byte for
    // byte.
    case .serviceDisabled: .authenticationError
    }
  }

  /// The envelope's sentence: NOT the short `ResponseMessage` value.
  ///
  /// Deferred to the error types themselves rather than transcribed again here. Nearly every
  /// failure a handler produces arrives as an `InterfaceError`, so this decides the `message`
  /// on most of the error responses the server sends, and a second copy of six sentences
  /// would drift silently.
  package var responseMessage: String {
    switch self {
    case .invalidRequest, .declined: BadRequest().responseMessage
    case .notFound: NotFound().responseMessage
    case .unavailable: ServiceUnavailable("").responseMessage
    // The gate's sentence goes in `message`, not in `error.message`. The reference's
    // Private API gate answers an `iMessage Error` whose envelope `message` is "Please make
    // sure you have completed the setup…" and whose `error.message` says which half failed,
    // so the long sentence a client shows a person is the ENVELOPE's. The two the other way
    // round is a different wire.
    case .helperUnavailable:
      "Please make sure you have completed the setup for the Private API, "
        + "and your helper is connected!"
    // NOT the gate's sentence. This case exists for a capability the reference has no
    // notion of (group creation through a user-installed Shortcut) so there is nothing to
    // match, and its own explanation is the whole reason it is a separate case.
    case .messagesFailed, .messagesUnconfirmed, .messagesUnsupported, .capabilityUnavailable:
      IMessageError().responseMessage
    // `Forbidden`'s own envelope sentence, for the same reason: one shape.
    case .serviceDisabled: Forbidden().responseMessage
    }
  }

  /// The DETAIL: which half of the gate failed, matching `checkPrivateApiStatus`.
  ///
  /// The reference distinguishes "not enabled" from "not connected" here, and a client
  /// diagnosing a setup problem needs to know which: one is a setting, the other is an
  /// injection that did not take.
  package var errorMessage: String {
    switch self {
    case .helperUnavailable: "iMessage Private API Helper is not connected!"
    default: body
    }
  }

  /// Only `capabilityUnavailable`, `serviceDisabled` with a service, and `declined` carry one.
  ///
  /// `helperUnavailable` does not: the reference's Private API gate sends the envelope and
  /// nothing else, and the two-way diff treats a key we add exactly like one we drop. The
  /// feature name goes to the log instead.
  ///
  /// `capabilityUnavailable` keeps it because there is nothing to diverge from: the
  /// reference has no Shortcut path, so it never produces this response at all.
  package var data: JSONValue? {
    switch self {
    case .capabilityUnavailable(_, let feature): .object(["feature": .string(feature)])
    // Named so a client can say WHICH integration to switch on rather than repeating the
    // sentence. A setting or flag gate has none and sends no data, as it never did; it names
    // its key in the sentence instead.
    case .serviceDisabled(_, let service?): .object(["service": .string(service)])
    // The word a client branches on; the sentence stays in `error.message`.
    case .declined(_, let reason): .object(["reason": .string(reason)])
    default: nil
    }
  }
}
