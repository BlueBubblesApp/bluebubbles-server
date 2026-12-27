//  HTTPAPIBuilder+Response
//  The stages of a request that run after admission and do not await anything: the validation
//  rules, and turning a `RouteResult` into bytes.
//
//  Apart from `HTTPAPIBuilder.swift` so `dispatch` reads as the order the stages run in, with
//  each stage's own reasoning beside its own code. The per-route timeouts are not here: they
//  are resolved once, by `ResolvedRoute`, for the router and the document alike.

import BBAuth
import BBCore
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdCore
import Logging
import NIOCore

extension HTTPAPIBuilder {

  // MARK: - Validation

  /// Runs the route's rule set, if the reference has one for it.
  ///
  /// Three sources, because the reference's validators read three different things and the
  /// shapes differ in a way the rules can see: a JSON body has real types, while query and
  /// path values are always strings (`after=5` is `"5"`, which passes `numeric` by coercion).
  ///
  /// A multipart body is read as its FORM FIELDS rather than as JSON. `POST /message/attachment`
  /// and `POST /message/attachment/chunk` are both `multipart/form-data`, and the reference
  /// validates their text fields.
  /// Parsing one as JSON would fail, leave every field absent, and 400 every attachment send on
  /// its `required` chatGuid: the exact client break this layer exists to avoid causing.
  static func validate(
    _ context: APIRequestContext, for route: RouteDefinition, logger: Logger
  ) throws {
    guard let ruleSet = ValidationRules.ruleSet(for: route.handlerID) else { return }

    let input: JSONValue
    switch ruleSet.source {
    case .query:
      input = .object(context.queryParameters.mapValues { .string($0) })
    case .path:
      input = .object(context.pathParameters.mapValues { .string($0) })
    case .body:
      if let contentType = context.header("Content-Type"),
        contentType.lowercased().contains("multipart/form-data")
      {
        // A body that will not parse is left empty rather than refused here: the handler
        // reports a malformed upload with its own message, and pre-empting it would change
        // which error a client sees for a broken multipart.
        let form = try? context.multipartForm()
        input = .object(form?.textFields.mapValues(JSONValue.string) ?? [:])
      } else {
        // Same rule as `RequestValues`: an absent or unparsable body is an empty object, so
        // the rule set decides whether that is acceptable rather than the parser.
        input = (try? context.jsonBody()) ?? .object([:])
      }
    }

    do {
      try RequestValidator.validate(input, against: ruleSet)
    } catch let refusal as BadRequest {
      // `info`, not `debug`: this is a client's request refused before any handler saw it,
      // so a support log wants it by default. The FIELD and the rule are in the sentence; the
      // value is not logged, because it is client content.
      logger.info(
        "Refused a request that failed validation",
        metadata: [
          "handler": .string(route.handlerID.rawValue),
          "reason": .string(refusal.errorMessage),
        ])
      throw refusal
    }
  }

  /// - Parameter encoding: threaded from the request. Only the JSON cases honor its gzip; a
  ///   file or byte stream is served as-is, because those bodies are already-compressed media
  ///   and gzipping one would cost CPU, grow it slightly, and force the whole file into the
  ///   heap that `FileBodySequence` exists to keep it out of.
  static func response(
    for result: RouteResult, encoding: ResponseEncoding = .plain, handler: HandlerID? = nil
  ) throws -> Response {
    switch result {
    case .data(let data, let metadata, let message):
      // The handler's own string wins; otherwise the route's table entry; otherwise
      // "Success". Looked up here rather than passed in by forty call sites, so a new
      // handler cannot forget to.
      let envelopeMessage = message ?? handler.flatMap(SuccessMessages.message(for:))
      return try jsonResponse(
        status: 200,
        envelope: .success(data, metadata: metadata, message: envelopeMessage),
        encoding: encoding
      )
    case .encoded(let shape, let metadata):
      return try response(
        for: .data(shape.json, metadata: metadata), encoding: encoding, handler: handler)
    case .encodedList(let rows, let metadata):
      return try response(
        for: .data(.array(rows.map(\.json)), metadata: metadata), encoding: encoding,
        handler: handler)
    case .noData:
      return try jsonResponse(status: 201, envelope: .noData(), encoding: encoding.uncompressed)
    case .envelope(let status, let envelope):
      return try jsonResponse(
        status: status, envelope: envelope, encoding: encoding)

    case .file(let path, let filename, let contentType):
      // Opened first, so a file that cannot be sent is an error response rather than a 200
      // with nothing behind it. See `FileBodySequence.opening(_:)`.
      let (body, size) = try FileBodySequence.opening(path)
      var headers = HTTPFields()
      headers[.contentType] = contentType ?? "application/octet-stream"
      if let filename {
        // Quoted, matching the reference's header exactly. Clients parse it for a name.
        // See `ContentDisposition.header(filename:)` for what escaping that survives.
        headers[.contentDisposition] = ContentDisposition.header(filename: filename)
      }
      // Content-Length, which the reference sets and this did not. Its own comment says why:
      // "so that clients can show download progress". Without it the response is chunked,
      // the client has no total, and the progress bar on a 500MB video sits at zero until it
      // finishes. From `fstat` on the descriptor being streamed, so it describes that file.
      headers[.contentLength] = String(size)
      // Streamed in chunks, so peak memory is the chunk size rather than the file size. NOT
      // sendfile: the bytes do pass through the heap; what holds is the bound, not the
      // mechanism.
      return Response(status: .ok, headers: headers, body: .init(asyncSequence: body))

    case .bytes(let data, let contentType):
      var headers = HTTPFields()
      headers[.contentType] = contentType
      return Response(status: .ok, headers: headers, body: .init(byteBuffer: .init(data: data)))

    case .cached(let inner, let validation):
      var response = try response(
        for: inner, encoding: encoding, handler: handler)
      apply(validation, to: &response.headers)
      return response
    case .notModified(let validation):
      // The same validators a 200 would carry, which RFC 9110 §15.4.5 asks of a 304, so the
      // client's stored copy is refreshed against them.
      var headers = HTTPFields()
      apply(validation, to: &headers)
      return Response(status: .notModified, headers: headers)

    case .raw(let status, let extra, let body, let contentType, _):
      // Sent as the handler built it: no envelope, no `?pretty`, no compression. A header
      // name that is not a valid field name is dropped rather than failing the answer.
      var headers = HTTPFields()
      for (name, value) in extra.sorted(by: { $0.key < $1.key }) {
        if let field = HTTPField.Name(name) { headers[field] = value }
      }
      if let contentType { headers[.contentType] = contentType }
      return Response(
        status: .init(code: status), headers: headers,
        body: body.map { .init(byteBuffer: .init(data: $0)) } ?? .init())
    }
  }

  static func apply(_ validation: CacheValidation, to headers: inout HTTPFields) {
    headers[.eTag] = validation.entityTag
    headers[.cacheControl] = validation.cacheControl
    headers[.xContentTypeOptions] = "nosniff"
  }

  static func jsonResponse(
    status: Int, envelope: ResponseEnvelope, encoding: ResponseEncoding
  ) throws -> Response {
    let data = try envelope.encoded(encoding.layout)
    var headers = HTTPFields()
    headers[.contentType] = "application/json"
    // On every JSON response, compressed or not: without it a cache in front of this server
    // can hand a compressed body to a client that never asked for one.
    headers[.vary] = "Accept-Encoding"

    if encoding.gzip, let compressed = ResponseCompression.gzip(data) {
      headers[.contentEncoding] = "gzip"
      return Response(
        status: .init(code: status), headers: headers, body: .init(byteBuffer: compressed))
    }

    return Response(
      status: .init(code: status),
      headers: headers,
      body: .init(byteBuffer: .init(data: data))
    )
  }

  /// Parses the RAW query rather than using `uri.queryParameters`.
  ///
  /// Hummingbird's own parser percent-decodes but does not turn `+` into a space, which
  /// Koa's does, so a client that encoded a space in its password as `+` authenticated
  /// against the Node server and not against this one. More importantly, going through one
  /// shared decoder is what makes the HTTP and socket surfaces agree by construction: they
  /// had two decoders with two different sets of rules, and a password that worked on one
  /// failed on the other with no way for a user to tell why.
  ///
  /// See `QueryStringDecoder` for the rules and the bugs behind them.
  static func queryParameters(from uri: URI) -> [String: String] {
    // A valueless `?pretty` yields an empty value, which is exactly what
    // `wantsPrettyJSON` checks for: presence, not truthiness.
    QueryStringDecoder.parse(uri.query.map { String($0) } ?? "")
  }

  static func headers(from request: Request) -> [String: String] {
    var result: [String: String] = [:]
    for field in request.headers {
      let name = field.name.canonicalName
      // Join repeated headers with `", "` per RFC 9110 (matching `HTTPListener`) so multi-proxy
      // `X-Forwarded-For` chains stay intact instead of losing earlier hops.
      if let existing = result[name] {
        result[name] = "\(existing), \(field.value)"
      } else {
        result[name] = field.value
      }
    }
    return result
  }
}

/// What a request asked of a JSON response's encoding.
package struct ResponseEncoding: Sendable, Equatable {
  package var layout: JSONLayout
  /// Whether the REQUEST said it can read gzip. Never inferred: a response is compressed
  /// only because a client said it could read one.
  package var gzip: Bool

  /// Compact and uncompressed, which is what a request that asked for nothing gets.
  package static let plain = ResponseEncoding(layout: .compact, gzip: false)

  /// The same layout, never compressed.
  package var uncompressed: ResponseEncoding { ResponseEncoding(layout: layout, gzip: false) }
}
