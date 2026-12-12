//  ErrorRenderer
//  Anything a request throws, as the envelope and status a client reads.
//
//  See `.claude/docs/api.md` § "On an error, `message` is a SENTENCE".

import BBCore
import BBDiagnostics
import Foundation
import Logging

package enum ErrorRenderer {

  /// The most human-readable sentence an arbitrary error can offer.
  ///
  /// One line, and deliberately: the rule lives in `DiagnosticText.sentence(for:)` and this
  /// is the transport layer's name for it. The steps are documented there and are NOT
  /// restated here, so they cannot fall out of date.
  ///
  /// Public because the interfaces layer needs the same sentence when it translates a
  /// backend failure into an `IMessageError`. Two rules for one question would drift, and
  /// the drift would only ever show up in somebody's error report.
  package static func message(for error: any Error) -> String {
    DiagnosticText.sentence(for: error)
  }

  /// Turns anything thrown into the envelope clients expect.
  ///
  /// An unrecognized error becomes a 500 whose `error.message` is the best sentence
  /// `message(for:)` can find. Anything that must not leak has to be a typed HTTPError with
  /// a deliberate message; there is no automatic redaction of the MESSAGE here, because a
  /// truncated or scrubbed one would make real failures undiagnosable from a client log.
  ///
  /// **A `BBError` is not mapped onto a status.** It is tempting: the protocol carries a
  /// `severity`, but severity answers "how bad is this", not "whose fault is it", and those
  /// are different questions: a `.warning` is not a 400, and guessing would silently move
  /// responses that clients have been reading as 500s since the Node server. So the status
  /// and the error type stay exactly where they were, and what the bridge recovers is the
  /// part that was being thrown away outright: the readable `body` on the wire, and `code`,
  /// `domain`, `severity` and the REDACTED `context` in the log. A `BBError` that wants a
  /// different status says so by being an `HTTPError` too, which is checked first.
  package static func render(_ error: any Error, logger: Logger) -> (
    status: Int, envelope: ResponseEnvelope
  ) {
    if let httpError = error as? any HTTPError {
      if httpError.status >= 500 {
        logger.error(
          "Request failed",
          metadata: [
            "status": .stringConvertible(httpError.status),
            "error": .string(httpError.errorMessage),
          ])
      }
      return (httpError.status, httpError.envelope())
    }

    logger.error("Unhandled error", metadata: diagnostics(for: error))
    // NOT `ServerError`'s own sentence. An exception that reaches here was never given a
    // status by anybody, and the reference says so in the envelope: its error middleware
    // answers "An unhandled error has occurred!" while a deliberately thrown `ServerError`
    // says "The server has encountered an error". A client can tell "this route decided to
    // fail" from "this server fell over" only because those two differ.
    let fallback = ServerError.unhandled(message(for: error))
    return (fallback.status, fallback.envelope())
  }

  /// What the log gets, which is strictly more than the client does.
  ///
  /// The full `String(describing:)` is always present: the client-facing message may be the
  /// friendly one, and a diagnosis needs the type. A `BBError` adds its structured fields,
  /// which is the whole reason the protocol carries them and the reason `DiagnosticValue`
  /// exists: `redactedDescription` renders a `.secret` as `••••`, so context can be logged
  /// without each call site having to remember what is sensitive.
  private static func diagnostics(for error: any Error) -> Logger.Metadata {
    var metadata: Logger.Metadata = ["error": .string(String(describing: error))]
    guard let bbError = error as? any BBError else { return metadata }
    metadata["code"] = .string(bbError.code)
    metadata["domain"] = .string(bbError.domain.rawValue)
    metadata["severity"] = .string(bbError.severity.rawValue)
    for (key, value) in bbError.context {
      metadata["context.\(key)"] = .string(value.redactedDescription)
    }
    return metadata
  }
}
