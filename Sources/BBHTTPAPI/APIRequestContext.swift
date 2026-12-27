//  APIRequestContext
//  What a request carries through the stages, without a Hummingbird type in it.
//
//  Transport-agnostic so the socket handshake can run the same authentication and
//  access-control stages (`Stages.swift`) as the router does.
//
//  See `docs/agents/api.md`.

import BBAuth
import BBCore
import Foundation

/// What the middleware chain carries. Transport-agnostic so the socket handshake can reuse
/// the auth and access-control stages without pulling in Hummingbird types.
package struct APIRequestContext: Sendable {
  package let method: HTTPMethod
  package let path: String
  package let queryParameters: [String: String]
  package let pathParameters: [String: String]
  package let headers: [String: String]
  package let peerAddress: String?
  /// The request's `Host`, which HTTP/2 and the header model here carry as `:authority` and
  /// so is not in `headers`. Read by the MCP stage, which treats a `Host` naming anything but
  /// loopback as the mark of a tunnel. Nil when the request named none.
  package let authority: String?
  /// The route this request matched, as the table declares it (`/api/v1/chat/:guid/read`).
  ///
  /// Distinct from `path`, which is what the caller sent. Nil only for a context built
  /// outside the router, which today means a test.
  package let routeTemplate: String?
  /// The request body, collected into memory. Nil on a route that takes a file when the body
  /// was a multipart form: that one is in `multipart`, with its files on disk.
  ///
  /// The size ceiling (`HTTPAPIConfiguration.maximumBodySize`) is enforced as it is
  /// collected, and it is a `.noCopy` `Data` referencing the collected `ByteBuffer`, so a
  /// body costs one allocation rather than two.
  ///
  /// `var` so the body can be attached AFTER authentication rather than before it. See
  /// the body step in `HTTPAPIBuilder.dispatch`: nothing in the auth chain reads a body,
  /// and collecting one first meant an unauthenticated caller could make the server buffer
  /// up to the cap before being asked who it was.
  package var body: Data?
  /// The form a route that takes a file received, read as it arrived by `UploadReceiver`,
  /// or the reason it could not be read. Nil on every other route, and for a body that was
  /// not a multipart form or had no bytes in it.
  ///
  /// A failure is carried rather than thrown where it happens, so a form that cannot be read
  /// is reported by the handler in its own words, after validation, exactly as one that was
  /// collected and parsed there is.
  ///
  /// Read it through `multipartForm()`, which answers for a collected body too.
  package var multipart: Result<MultipartForm, MultipartForm.MultipartError>?
  package var principal: AuthenticatedPrincipal?
  package var identity: ClientIdentity
  /// Where the request came from, on a route declaring `.mcpToken`; nil on every other. Set
  /// by `MCPAccessStage` before the credential is read. See `MCPReach`.
  package var reach: MCPReach?

  package init(
    method: HTTPMethod,
    path: String,
    queryParameters: [String: String] = [:],
    pathParameters: [String: String] = [:],
    headers: [String: String] = [:],
    peerAddress: String? = nil,
    authority: String? = nil,
    routeTemplate: String? = nil,
    body: Data? = nil
  ) {
    self.method = method
    self.path = path
    self.queryParameters = queryParameters
    self.pathParameters = pathParameters
    self.headers = headers
    self.peerAddress = peerAddress
    self.authority = authority
    self.routeTemplate = routeTemplate
    self.body = body
    self.principal = nil
    self.identity = .unresolved
    self.reach = nil
  }

  /// What an authentication failure is recorded against: the route TEMPLATE, never the
  /// resolved path.
  ///
  /// A resolved path is `/api/v1/chat/iMessage;-;+12025550143/read` — a phone number, and one
  /// an UNAUTHENTICATED caller chooses. Put into `AuthFailureRecord.path`, which
  /// `GET /api/v1/server/security/failures` serializes verbatim and the Security page renders
  /// verbatim, it lets anyone who can reach the port write an address into the operator's
  /// screen and into the server's own API.
  ///
  /// `AuthenticationStage.admit` already refuses to put this value in a LOG, and says why in
  /// place. The failure record is the same value on a longer journey, and no scanner covers
  /// it: `LogRedactionPolicyTests` reads `logger.<level>` calls, and this is not one.
  ///
  /// The template is also the more useful answer. "Which route is being guessed at" is the
  /// question that list exists to answer, and every caller of one route shares an entry
  /// instead of producing a distinct-looking row per GUID.
  package var auditPath: String {
    // Never `path` as the fallback: that is the leak. A context with no template did not
    // come from the router, so there is no route to name.
    routeTemplate ?? "(unmatched)"
  }

  /// The address a refusal is recorded against: the identity access control RESOLVED, which
  /// honors a trusted proxy's forwarding header and so names the client rather than the
  /// tunnel in front of it; the peer when `admit` has not run yet. Nil when nothing identified
  /// the caller. The rule is `AuthenticationGate.Caller.auditAddress`, so a license refusal
  /// names the same client an authentication refusal does.
  package var auditClientAddress: String? {
    AuthenticationGate.Caller(identity: identity, peerAddress: peerAddress, route: auditPath)
      .auditAddress
  }

  /// The request's multipart form, wherever it was read: as it arrived on a route that takes
  /// a file, or from the collected body on any other.
  ///
  /// The one way to a form's parts, so the validation layer and a handler cannot read the
  /// same request differently.
  ///
  /// - Returns: nil when the body is not a multipart form, or has no bytes in it.
  /// - Throws: `MultipartForm.MultipartError` for a form that cannot be read.
  package func multipartForm() throws -> MultipartForm? {
    if let multipart { return try multipart.get() }
    guard let contentType = header("content-type"),
      contentType.lowercased().contains("multipart/form-data"),
      let body, !body.isEmpty
    else { return nil }
    return try MultipartForm.parse(body: body, contentType: contentType)
  }

  /// Decodes the body as JSON.
  ///
  /// Returns nil rather than throwing for an absent body, so a handler can tell "no body"
  /// from "malformed body": the first is a client that forgot a field, the second is a
  /// client sending something else entirely, and they deserve different messages.
  package func jsonBody() throws -> JSONValue? {
    guard let body, !body.isEmpty else { return nil }
    return try JSONValue.parse(body)
  }

  /// Case-insensitive, because header casing is not guaranteed across HTTP versions.
  package func header(_ name: String) -> String? {
    let lowered = name.lowercased()
    for (key, value) in headers where key.lowercased() == lowered {
      return value
    }
    return nil
  }

  /// `?pretty` with any value (including empty) turns on pretty-printed JSON. Presence,
  /// not truthiness, which is what the reference does.
  package var wantsPrettyJSON: Bool { queryParameters.keys.contains("pretty") }

  /// Whether this client said it can read a gzip-encoded response.
  ///
  /// The only thing that turns compression on. A response is never compressed because it is
  /// large, or because a route looks expensive: it is compressed because the caller sent
  /// `Accept-Encoding` naming gzip, which is what makes the change unobservable to a client
  /// that did not. See `ResponseCompression`.
  package var acceptsGzipEncoding: Bool {
    ResponseCompression.accepts(header("Accept-Encoding"))
  }

  /// Both of the above, as the response builders take them.
  package var responseEncoding: ResponseEncoding {
    ResponseEncoding(layout: wantsPrettyJSON ? .pretty : .compact, gzip: acceptsGzipEncoding)
  }
}
