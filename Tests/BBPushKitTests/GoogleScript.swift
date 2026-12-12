//  GoogleScript
//  What Google answers, written as a table, spoken through the one transport protocol.
//
//  A provisioning test is a script of Google's replies keyed on the URL asked, and reads best
//  as one: a status and a body per request. Each script here is an `HTTPTransport` by way of
//  this protocol, so the clients under test take it exactly where the composition root hands
//  them the real transport; there is no second transport seam for push.

import BBHTTPClient
import Foundation

protocol GoogleScript: HTTPTransport {
  /// Google's answer to one request.
  func perform(
    method: String, url: String, headers: [String: String], body: Data?
  ) async throws -> (status: UInt, body: Data)
}

extension GoogleScript {
  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    let (status, body) = try await perform(
      method: request.method, url: request.url.absoluteString, headers: request.headers,
      body: request.body)
    return HTTPResponse(status: Int(status), body: body)
  }
}
