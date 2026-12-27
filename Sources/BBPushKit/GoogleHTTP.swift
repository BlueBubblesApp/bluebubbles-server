//  GoogleHTTP
//  The REST plumbing under everything else in this module.
//
//  There is no Swift `firebase-admin`, so every Google interaction here is an HTTP request.
//  Concentrating them in one place means authentication, retry and error decoding are written
//  once rather than per API.
//
//  See `docs/EVENTS.md`.

import BBCore
import BBHTTPClient
import Foundation
import Logging

package enum GoogleAPIError: BBError {
  /// A non-2xx response. `status` and `message` come from Google's error envelope when it
  /// supplies one, which it usually does and which is far more useful than the status alone.
  case requestFailed(status: UInt, code: String?, message: String)
  case transportFailed(reason: String)
  case decodingFailed(reason: String)

  /// Whether Google refused the request on authentication or authorization grounds.
  var isAuthenticationFailure: Bool {
    if case .requestFailed(let status, _, _) = self { return status == 401 || status == 403 }
    return false
  }

  /// Whether the bearer token itself was rejected (401), warranting one token re-mint.
  /// A 403 is an IAM permission error and re-minting the same account's JWT cannot fix it.
  var isTokenExpired: Bool {
    if case .requestFailed(let status, _, _) = self { return status == 401 }
    return false
  }
}

extension HTTPTransport {
  /// One request to Google: the URL parsed, the response capped, and a request that got no
  /// answer reported as `transportFailed`. Every call in this module comes through here, so
  /// the timeout and the cap are one decision rather than one per API.
  ///
  /// Thirty seconds of silence and four megabytes: none of these APIs answers with more than
  /// a few hundred kilobytes, and an error page from a captive portal or a proxy can be any
  /// size at all.
  func google(
    method: String, url: String, headers: [String: String], body: Data?
  ) async throws -> HTTPResponse {
    guard let target = URL(string: url) else {
      throw GoogleAPIError.transportFailed(reason: "\(url) is not a URL")
    }
    do {
      return try await send(
        HTTPRequest(
          method: method, url: target, headers: headers, body: body, timeout: .seconds(30),
          redirects: .followDroppingCredentialsOffHost))
    } catch let error as HTTPTransportError {
      throw GoogleAPIError.transportFailed(reason: DiagnosticText.sentence(for: error))
    }
  }
}

// MARK: - Authenticated calls

/// Issues authenticated requests against Google's APIs.
package struct GoogleAPIClient: Sendable {

  private let http: any HTTPTransport
  /// Any token source, not `GoogleTokenProvider` specifically: that concrete type is what
  /// kept the interactive setup flow from being able to use this client at all.
  private let tokens: any AccessTokenProviding
  private let logger: Logger

  package init(
    http: any HTTPTransport,
    tokens: any AccessTokenProviding,
    logger: Logger = Logger(label: "bluebubbles.push.api")
  ) {
    self.http = http
    self.tokens = tokens
    self.logger = logger
  }

  /// Performs a request, retrying once on an authentication failure with a fresh token.
  ///
  /// The retry is not generic resilience; it is specifically for a token Google has
  /// decided to stop honoring early, which does happen (key rotation, revoked grants). Any
  /// other failure is returned as-is, because retrying a 400 just produces another 400.
  @discardableResult
  package func send(
    method: String,
    url: String,
    body: Data? = nil,
    extraHeaders: [String: String] = [:]
  ) async throws -> Data {
    do {
      return try await attempt(method: method, url: url, body: body, extraHeaders: extraHeaders)
    } catch let error as GoogleAPIError where error.isTokenExpired {
      logger.debug("Google rejected the access token; re-minting and retrying once")
      await tokens.invalidate()
      return try await attempt(method: method, url: url, body: body, extraHeaders: extraHeaders)
    }
  }

  private func attempt(
    method: String,
    url: String,
    body: Data?,
    extraHeaders: [String: String]
  ) async throws -> Data {
    let token = try await tokens.token()
    var headers = extraHeaders
    headers["Authorization"] = "Bearer \(token.value)"
    headers["Accept"] = "application/json"
    if body != nil { headers["Content-Type"] = "application/json" }

    let response = try await http.google(method: method, url: url, headers: headers, body: body)
    guard response.isSuccess else {
      throw Self.decodeError(status: UInt(response.status), body: response.body)
    }
    return response.body
  }

  /// A response body as the shape a call expects, or `decodingFailed` naming the call.
  ///
  /// The provisioner read a dozen responses with `try?`, which turned a changed response
  /// shape into "no projects", "no keys", "no apps", a quiet empty answer where the true
  /// one was "Google said something this build does not understand". A shape this build
  /// cannot read is a failure of THIS build, and it has to say so.
  package static func decode<T: Decodable>(
    _ type: T.Type, from data: Data, describing call: String
  ) throws -> T {
    do {
      return try JSONDecoder().decode(T.self, from: data)
    } catch {
      throw GoogleAPIError.decodingFailed(
        reason: "\(call) answered in a shape this build cannot read: \(error)")
    }
  }

  /// The `@type` of the detail FCM v1 attaches to a send it refused, carrying its own code.
  static let fcmErrorType = "type.googleapis.com/google.firebase.fcm.v1.FcmError"

  /// Google's error envelope is `{"error": {"code": …, "status": …, "message": …,
  /// "details": [{"@type": …}, …]}}`. Reading it turns "403" into something a user can act on.
  ///
  /// `code` is the MOST SPECIFIC code the response gives: FCM's own `errorCode` when a detail
  /// of type `FcmError` carries one, otherwise the canonical `status`. The difference is the
  /// whole of token pruning. A dead device is HTTP 404 with `status: "NOT_FOUND"` and
  /// `errorCode: "UNREGISTERED"` in the detail, and `NOT_FOUND` alone is also what a wrong
  /// project id in the URL answers, for every device at once: reading only `status` made a
  /// dead token and a misconfigured server indistinguishable. Every other Google API this
  /// module calls sends no `FcmError`, so for them `code` is the `status` it always was.
  static func decodeError(status: UInt, body: Data) -> GoogleAPIError {
    struct Envelope: Decodable {
      struct Failure: Decodable {
        let status: String?
        let message: String?
        let details: [Detail]?
      }
      /// One entry of `details`. Every field optional: the other detail types
      /// (`google.rpc.BadRequest`, `QuotaFailure`) carry fields of their own and none of
      /// these, and must not fail the envelope.
      struct Detail: Decodable {
        let type: String?
        let errorCode: String?
        enum CodingKeys: String, CodingKey {
          case type = "@type"
          case errorCode
        }
      }
      let error: Failure?
    }
    // `try?` as a probe: an envelope that is not Google's falls through to the raw body
    // below, which is the report.
    let decoded = try? JSONDecoder().decode(Envelope.self, from: body)
    let fcmCode = decoded?.error?.details?.first { $0.type == fcmErrorType }?.errorCode
    return .requestFailed(
      status: status,
      code: fcmCode ?? decoded?.error?.status,
      message: decoded?.error?.message
        ?? String(decoding: body.prefix(512), as: UTF8.self)
    )
  }
}

// MARK: - Token exchange

/// Exchanges a signed assertion at Google's token endpoint.
package struct GoogleTokenExchanger: TokenExchanging {

  private let http: any HTTPTransport

  package init(http: any HTTPTransport) {
    self.http = http
  }

  package func exchange(assertion: String, tokenURI: String) async throws -> AccessToken {
    // Form-encoded, not JSON: RFC 7523 §2.1, and Google enforces it.
    let form = [
      "grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer",
      "assertion=\(assertion)",
    ].joined(separator: "&")

    let response = try await http.google(
      method: "POST",
      url: tokenURI,
      headers: ["Content-Type": "application/x-www-form-urlencoded"],
      body: Data(form.utf8)
    )
    let (status, data) = (UInt(response.status), response.body)

    guard (200...299).contains(status) else {
      throw GoogleAuthError.tokenRequestFailed(
        status: status,
        body: String(decoding: data.prefix(512), as: UTF8.self)
      )
    }

    struct Response: Decodable {
      let accessToken: String
      let expiresIn: Int
      enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case expiresIn = "expires_in"
      }
    }
    guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
      throw GoogleAuthError.malformedTokenResponse
    }
    return AccessToken(
      value: response.accessToken,
      expiresAt: Date().addingTimeInterval(TimeInterval(response.expiresIn))
    )
  }
}

extension GoogleAPIError {
  package var code: String {
    switch self {
    case .requestFailed: "google.request_failed"
    case .transportFailed: "google.transport_failed"
    case .decodingFailed: "google.decoding_failed"
    }
  }

  package var domain: Subsystem { .push }

  package var title: String { "A request to Google failed" }

  package var body: String {
    switch self {
    case .requestFailed(let status, let code, let message):
      code.map { "Google returned \(status) \($0): \(message)" }
        ?? "Google returned \(status): \(message)"
    case .transportFailed(let reason):
      "The request never reached Google: \(reason)"
    case .decodingFailed(let reason):
      "Google's reply could not be read: \(reason)"
    }
  }

  package var context: [String: DiagnosticValue] {
    if case .requestFailed(let status, _, _) = self { return ["status": .int(Int(status))] }
    return [:]
  }
}
