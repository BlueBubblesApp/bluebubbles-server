//  JSONRPC
//  JSON-RPC 2.0 as the Model Context Protocol uses it: one message per body, read once.
//
//  MCP narrows JSON-RPC in three ways, and each is decided here so the dispatcher never
//  meets a message it has to second-guess:
//
//  - **No batches.** No revision this server speaks carries them, so an array body is an
//    invalid request rather than a list to answer one by one. Answering a batch would be a
//    second, unaudited way to call a tool many times in one admitted request.
//  - **A request id is a string or an integer, never null and never a fraction.** A null id
//    is how JSON-RPC answers a message it could not read, so a request that used one could
//    not be told apart from its own error.
//  - **`params` is an object.** MCP carries per-request metadata in `params._meta`, which a
//    positional array has no place for.
//
//  A body that is not a message at all is a `failure` with the id it carried, when one could
//  be read, so the answer still correlates.

import BBCore
import Foundation

/// The id a request carried, echoed on its response with its JSON type intact.
package enum JSONRPCID: Sendable, Hashable {
  case string(String)
  case number(Int64)

  var json: JSONValue {
    switch self {
    case .string(let value): .string(value)
    case .number(let value): .int64(value)
    }
  }

  /// The id in `value`, when it is one MCP allows.
  init?(_ value: JSONValue?) {
    switch value {
    case .string(let text): self = .string(text)
    case .int(let number): self = .number(Int64(number))
    case .int64(let number): self = .number(number)
    default: return nil
    }
  }
}

/// A JSON-RPC error object.
package struct JSONRPCError: Sendable, Equatable {
  package let code: Int
  package let message: String
  package let data: JSONValue?

  package init(code: Int, message: String, data: JSONValue? = nil) {
    self.code = code
    self.message = message
    self.data = data
  }

  // The standard codes.
  package static let parseErrorCode = -32700
  package static let invalidRequestCode = -32600
  package static let methodNotFoundCode = -32601
  package static let invalidParamsCode = -32602
  package static let internalErrorCode = -32603
  // The codes MCP 2026-07-28 allocates.
  package static let headerMismatchCode = -32020
  package static let unsupportedProtocolVersionCode = -32022

  // The codes the Events extension allocates.
  package static let notFoundCode = -32023
  package static let forbiddenCode = -32024

  static let unparseable = JSONRPCError(
    code: parseErrorCode, message: "Parse error: the body is not valid JSON")

  static func invalidRequest(_ detail: String) -> JSONRPCError {
    JSONRPCError(code: invalidRequestCode, message: "Invalid request: \(detail)")
  }

  static func methodNotFound(_ method: String) -> JSONRPCError {
    JSONRPCError(code: methodNotFoundCode, message: "Method not found: \(method)")
  }

  static func invalidParams(_ detail: String) -> JSONRPCError {
    JSONRPCError(code: invalidParamsCode, message: "Invalid params: \(detail)")
  }

  static func internalError(_ detail: String) -> JSONRPCError {
    JSONRPCError(code: internalErrorCode, message: detail)
  }

  static func unknownEvent(_ name: String) -> JSONRPCError {
    JSONRPCError(
      code: notFoundCode, message: "Unknown event: \(name)",
      data: .object(["kind": .string("event")]))
  }

  static func forbidden(_ reason: String) -> JSONRPCError {
    JSONRPCError(
      code: forbiddenCode, message: "Forbidden: \(reason)",
      data: .object(["reason": .string(reason)]))
  }

  static func headerMismatch(_ detail: String) -> JSONRPCError {
    JSONRPCError(code: headerMismatchCode, message: "Header mismatch: \(detail)")
  }

  static func unsupportedProtocolVersion(requested: String) -> JSONRPCError {
    JSONRPCError(
      code: unsupportedProtocolVersionCode, message: "Unsupported protocol version",
      data: .object([
        "supported": .array(MCPProtocolVersion.supported.map { .string($0) }),
        "requested": .string(requested),
      ]))
  }

  var json: JSONValue {
    var fields: [String: JSONValue] = ["code": .int(code), "message": .string(message)]
    if let data { fields["data"] = data }
    return .object(fields)
  }
}

/// One message a client posted.
enum JSONRPCMessage: Sendable, Equatable {
  case request(id: JSONRPCID, method: String, params: JSONValue?)
  case notification(method: String)
  /// A result or an error. This server sends no requests, so there is nothing for it to answer.
  case response
}

enum JSONRPCCodec {

  enum Parsed: Sendable, Equatable {
    case message(JSONRPCMessage)
    case failure(JSONRPCError, id: JSONRPCID?)
  }

  static func parse(_ body: Data) -> Parsed {
    let value: JSONValue
    do {
      value = try JSONValue.parse(body)
    } catch {
      return .failure(.unparseable, id: nil)
    }
    if case .array = value {
      return .failure(
        .invalidRequest("batches are not part of any protocol revision this server speaks"),
        id: nil)
    }
    guard case .object(let fields) = value else {
      return .failure(.invalidRequest("a message is a JSON object"), id: nil)
    }
    let id = JSONRPCID(fields["id"])
    guard fields["jsonrpc"] == .string("2.0") else {
      return .failure(.invalidRequest("`jsonrpc` must be \"2.0\""), id: id)
    }
    guard let methodValue = fields["method"] else {
      if fields["result"] != nil || fields["error"] != nil { return .message(.response) }
      return .failure(.invalidRequest("a message names a `method`"), id: id)
    }
    guard case .string(let method) = methodValue, !method.isEmpty else {
      return .failure(.invalidRequest("`method` must be a non-empty string"), id: id)
    }
    guard fields["id"] != nil else { return .message(.notification(method: method)) }
    guard let id else {
      return .failure(.invalidRequest("`id` must be a string or an integer"), id: nil)
    }
    let params = fields["params"]
    if let params, !params.isNull {
      guard case .object = params else {
        return .failure(.invalidParams("`params` must be an object"), id: id)
      }
      return .message(.request(id: id, method: method, params: params))
    }
    return .message(.request(id: id, method: method, params: nil))
  }

  static func result(_ result: JSONValue, id: JSONRPCID) -> JSONValue {
    .object(["jsonrpc": .string("2.0"), "id": id.json, "result": result])
  }

  /// An error response. With no id the member is left out, which is what both the JSON-RPC
  /// envelope and the MCP transport allow for a message whose id could not be read.
  static func error(_ error: JSONRPCError, id: JSONRPCID?) -> JSONValue {
    var fields: [String: JSONValue] = ["jsonrpc": .string("2.0"), "error": error.json]
    if let id { fields["id"] = id.json }
    return .object(fields)
  }
}
