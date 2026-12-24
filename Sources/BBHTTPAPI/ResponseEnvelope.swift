//  ResponseEnvelope
//  The envelope every JSON response uses, and the error vocabulary inside it.
//
//  Frozen (AGENTS.md rule 1): `status`, `error.type` and the omitted-when-absent `data` and
//  `metadata` are what a client branches on, and the parity harness diffs them. The
//  envelope's `message` and `error.message` are wording; see `HTTPErrors.swift`.
//
//  In BBHTTPAPI because the HTTP layer renders it, and its other two readers (the handlers and
//  the OpenAPI generator) both sit on this target. Not with the message serializers: those
//  depend on the `chat.db` repositories, and `Tools/package-graph/check.py` refuses any path
//  from the route table to them.

import BBCore
import Foundation

package enum ResponseMessage: String, Sendable {
  case success = "Success"
  case badRequest = "Bad Request"
  case serverError = "Server Error"
  case unauthorized = "Unauthorized"
  case forbidden = "Forbidden"
  case noData = "No Data"
  case notFound = "Not Found"
  case unknownIMessageError = "Unknown iMessage Error"
  case gatewayTimeout = "Gateway Timeout"
}

package enum ErrorType: String, Sendable, CaseIterable {
  case serverError = "Server Error"
  /// Spelled DATABSE_ERROR in the original enum. The wire value is what matters.
  case databaseError = "Database Error"
  case iMessageError = "iMessage Error"
  case socketError = "Socket Error"
  case validationError = "Validation Error"
  case authenticationError = "Authentication Error"
  case gatewayTimeout = "Gateway Timeout"
  /// Only ever emitted by a route that declares a subscription tier, which is never a v1
  /// route. Additive to the reference's enum, and safe for that reason: a client that has
  /// never called a gated route can never receive it.
  case paymentRequired = "Payment Required"
}

/// The envelope every JSON response uses.
///
/// `data` and `metadata` are OMITTED when absent: never emitted as null. The parity harness
/// asserts this, since null-vs-absent is a real difference to a strict parser.
package struct ResponseEnvelope: Sendable {
  package let status: Int
  package let message: String
  package let error: ErrorBody?
  package let data: JSONValue?
  package let metadata: JSONValue?
  /// Emitted only when set, and **nothing in this server sets it**.
  ///
  /// This said "always present on socket responses". It is not: the field defaults to nil and
  /// is omitted from the encoding when nil, and the only call site passing a value anywhere is
  /// a serialization test.
  ///
  /// It is not a missing field either, which is the part worth being precise about. The
  /// reference sets `encrypted = false` on every ACK response to an inbound socket command,
  /// and this server answers no inbound socket commands, so there is no ack envelope built
  /// from this type for it to sit on. The one ack it does send, the heartbeat's pong, is a
  /// fixed value in `BBSocketIO` and carries `encrypted: false` itself. Socket broadcasts
  /// carry the raw object in both servers, and HTTP responses carry no `encrypted` in either.
  ///
  /// The field stays so that whoever implements the inbound command surface has it to hand,
  /// and must set it: the reference does so unconditionally. See `docs/EVENTS.md`.
  package let encrypted: Bool?

  package init(
    status: Int,
    message: String,
    error: ErrorBody? = nil,
    data: JSONValue? = nil,
    metadata: JSONValue? = nil,
    encrypted: Bool? = nil
  ) {
    self.status = status
    self.message = message
    self.error = error
    self.data = data
    self.metadata = metadata
    self.encrypted = encrypted
  }

  /// HTTP 200.
  ///
  /// `message` defaults to "Success" and is overridden per route. It is NOT decorative: the
  /// reference gives about forty routes their own string (`"Ping received!"`,
  /// `"Successfully fetched messages!"`) and every one of them was answering "Success"
  /// here. Found by diffing a live Electron server; see `SuccessMessages`.
  package static func success(
    _ data: JSONValue? = nil,
    metadata: JSONValue? = nil,
    message: String? = nil
  ) -> Self {
    ResponseEnvelope(
      status: 200, message: message ?? ResponseMessage.success.rawValue,
      data: data, metadata: metadata)
  }

  /// HTTP 201 with "No Data". Used by POST /facetime/leave/:call_uuid.
  package static func noData() -> Self {
    ResponseEnvelope(status: 201, message: ResponseMessage.noData.rawValue)
  }

  package func encoded(_ layout: JSONLayout = .compact) throws -> Data {
    var object: [String: JSONValue] = [
      "status": .int(status),
      "message": .string(message),
    ]
    if let encrypted { object["encrypted"] = .bool(encrypted) }
    if let error {
      object["error"] = .object([
        "type": .string(error.type.rawValue),
        "message": .string(error.message),
      ])
    }
    if let data { object["data"] = data }
    if let metadata { object["metadata"] = metadata }

    return try JSONValue.object(object).serialize(layout)
  }
}

package struct ErrorBody: Sendable {
  package let type: ErrorType
  package let message: String
  package init(type: ErrorType, message: String) {
    self.type = type
    self.message = message
  }
}
