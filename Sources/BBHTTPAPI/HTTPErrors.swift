//  HTTPErrors
//  The error envelope, which is part of the client contract in all three of its fields.
//
//  **`message` is a sentence; `error.message` is the detail.** Not the other way round: the
//  reference sends "The requested resource was not found" in `message` and puts the short
//  `ResponseMessage` value ("Not Found", "Bad Request") in `error.message` as the DEFAULT
//  detail. `message` is the one field a client is most likely to show a person.
//
//  The reference's error constructors take `{ message, error }` (a sentence and a detail) and
//  the initializers below take the same two in the same order of importance, with `message:`
//  spelled the same way so the two can be read side by side.
//
//  Two more are load-bearing and easy to "fix" into a break:
//    - NotFound reports "Database Error", not "Not Found". Odd, but shipped.
//    - IMessageError returns HTTP 500, and it is the response clients depend on most: a send
//      failure comes back as 500 with the serialized Message in `data`.
//
//  See `.claude/docs/api.md`.

import BBCore
import BBLicenseModel
import Foundation

package protocol HTTPError: Error, Sendable {
  var status: Int { get }
  var errorType: ErrorType { get }
  var responseMessage: String { get }
  var errorMessage: String { get }
  var data: JSONValue? { get }
}

extension HTTPError {
  package var data: JSONValue? { nil }

  package func envelope() -> ResponseEnvelope {
    ResponseEnvelope(
      status: status,
      message: responseMessage,
      error: ErrorBody(type: errorType, message: errorMessage),
      data: data
    )
  }
}

package struct Unauthorized: HTTPError {
  package let status = 401
  package let errorType = ErrorType.authenticationError
  package let responseMessage: String
  package let errorMessage: String

  package init(
    _ detail: String = ResponseMessage.unauthorized.rawValue,
    message: String = "You are not authorized to access this resource"
  ) {
    self.errorMessage = detail
    self.responseMessage = message
  }
}

package struct Forbidden: HTTPError {
  package let status = 403
  package let errorType = ErrorType.authenticationError
  package let responseMessage: String
  package let errorMessage: String

  package init(
    _ detail: String = ResponseMessage.forbidden.rawValue,
    message: String = "You are forbidden from accessing this resource"
  ) {
    self.errorMessage = detail
    self.responseMessage = message
  }
}

package struct BadRequest: HTTPError {
  package let status = 400
  package let errorType = ErrorType.validationError
  package let responseMessage: String
  package let errorMessage: String

  package init(
    _ detail: String = ResponseMessage.badRequest.rawValue,
    message: String = "You've made a bad request! Please check your request params & body"
  ) {
    self.errorMessage = detail
    self.responseMessage = message
  }
}

/// 404 pairs with "Database Error". Not a typo on our part; it is what ships.
package struct NotFound: HTTPError {
  package let status = 404
  package let errorType = ErrorType.databaseError
  package let responseMessage: String
  package let errorMessage: String

  package init(
    _ detail: String = ResponseMessage.notFound.rawValue,
    message: String = "The requested resource was not found"
  ) {
    self.errorMessage = detail
    self.responseMessage = message
  }
}

/// 413, for a request body past its ceiling: `maximumBodySize` for one collected into
/// memory, `maximumUploadSize` for the files of an upload.
///
/// Paired with `validationError` rather than `serverError`: the size limit is the client's
/// constraint to respect, and a client that retries a 500 forever will stop on a 4xx.
package struct PayloadTooLarge: HTTPError {
  package let status = 413
  package let errorType = ErrorType.validationError
  package let responseMessage = "You've made a bad request! Please check your request params & body"
  package let errorMessage: String

  package init(limit: Int) {
    self.errorMessage = "Request body exceeds the \(limit / (1024 * 1024)) MB limit"
  }
}

package struct ServerError: HTTPError {
  package let status = 500
  package let errorType = ErrorType.serverError
  package let responseMessage: String
  package let errorMessage: String

  package init(
    _ detail: String = ResponseMessage.serverError.rawValue,
    message: String = "The server has encountered an error"
  ) {
    self.errorMessage = detail
    self.responseMessage = message
  }

  /// The envelope for something nobody typed a status for.
  ///
  /// Its own constructor because the reference has one: an exception that reaches the error
  /// middleware without being an `HTTPError` does NOT get `ServerError`'s sentence, it gets
  /// "An unhandled error has occurred!", which is how a client tells "this route decided to
  /// fail" from "this server fell over". Losing that distinction is losing a diagnostic.
  package static func unhandled(_ detail: String) -> ServerError {
    ServerError(detail, message: "An unhandled error has occurred!")
  }
}

/// HTTP 500 with the serialized Message in `data`.
///
/// This is the shape clients rely on for a failed send, so it must not become a 4xx however
/// much more correct that would be.
package struct IMessageError: HTTPError {
  package let status = 500
  package let errorType = ErrorType.iMessageError
  package let responseMessage: String
  package let errorMessage: String
  package let data: JSONValue?

  package init(
    _ detail: String = ResponseMessage.unknownIMessageError.rawValue,
    message: String = "iMessage has encountered an error",
    data: JSONValue? = nil
  ) {
    self.errorMessage = detail
    self.responseMessage = message
    self.data = data
  }

  /// Raised when a route needs the Private API and the helper is not connected.
  ///
  /// The long sentence ("Please make sure…") is the ENVELOPE's `message` and the short one
  /// ("iMessage Private API Helper is not connected!") is `error.message`, as the reference
  /// sends them. The other way round, the gate every Private API route meets first would
  /// answer in a different shape from the interface layer's own refusal for the same
  /// condition (`InterfaceError+HTTP`).
  package static func helperUnavailable() -> IMessageError {
    IMessageError(
      "iMessage Private API Helper is not connected!",
      message: "Please make sure you have completed the setup for the Private API, "
        + "and your helper is connected!"
    )
  }
}

/// 503, for a dependency that is configured but not usable: chiefly a chat.db
/// this server cannot read.
///
/// Distinct from `ServerError`: 500 says this server is broken, 503 says a thing it needs is
/// not available right now, which is the difference between "report a bug" and "grant Full
/// Disk Access".
package struct ServiceUnavailable: HTTPError {
  package let status = 503
  package let errorType = ErrorType.serverError
  package let responseMessage: String
  package let errorMessage: String

  package init(_ detail: String, message: String = "The server has encountered an error") {
    self.errorMessage = detail
    self.responseMessage = message
  }
}

package struct GatewayTimeout: HTTPError {
  package let status = 504
  package let errorType = ErrorType.gatewayTimeout
  package let responseMessage: String
  package let errorMessage: String

  package init(
    _ detail: String = "The data in your request took too long to get to the server!",
    message: String = "The server took too long to response!"
  ) {
    self.errorMessage = detail
    self.responseMessage = message
  }

  /// The timeout body is built by hand rather than by the standard error path, and its
  /// `message` embeds the elapsed milliseconds.
  package static func envelope(afterMilliseconds elapsed: Int) -> ResponseEnvelope {
    ResponseEnvelope(
      status: 504,
      message: "The request timed-out after \(elapsed) ms!",
      error: ErrorBody(
        type: .gatewayTimeout,
        message: "The data in your request took too long to get to the server!"
      )
    )
  }
}

/// 402, for a route that declares a subscription tier the server does not hold.
///
/// **Never reachable on a v1 route**, which is what makes a new `ErrorType` case safe here: a
/// client that has only ever called the Node-compatible surface cannot receive this response.
/// `SubscriptionGateTests` pins that.
///
/// The sentence split matters and is easy to get backwards: `message` is what a person is
/// shown, `error.message` is the detail. `LicenseRefusal` owns both the wire `reason` and the
/// sentence, so the two can never disagree about why this was refused.
///
/// `data` carries enough for a client to render the right button without a second request:
/// which tier is needed, which is held, when a subscription ended, and where to go. It carries
/// no license key, no customer id and no token — whoever can read a 402 is not necessarily the
/// person who bought the license.
package struct PaymentRequired: HTTPError {
  package let status = 402
  package let errorType = ErrorType.paymentRequired
  package let responseMessage = "This feature requires a BlueBubbles subscription"
  package let errorMessage: String
  package let data: JSONValue?

  package init(refusal: LicenseRefusal, required: SubscriptionTier, held: SubscriptionTier?) {
    self.errorMessage = refusal.sentence

    var fields: [String: JSONValue] = [
      "reason": .string(refusal.reason),
      "required_tier": .string(required.id),
      "current_tier": held.map { JSONValue.string($0.id) } ?? .null,
      "purchase_url": .string(LicenseLinks.purchase),
    ]
    // Epoch milliseconds, matching every other date this API emits. Present only when we
    // actually know it — an absent field says "no subscription end is known", where a null
    // or a zero would invite a client to render 1970.
    if case .expired(let date) = refusal {
      fields["subscription_ended_at"] = .int(Int(date.epochMilliseconds))
    }
    self.data = .object(fields)
  }
}
