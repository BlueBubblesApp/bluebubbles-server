//  AuthEnrollmentSecurityTests
//  Security invariants on `POST /api/v2/auth/register`.
//
//  Two regressions pinned end-to-end against the real `AuthHandlers`, `AdditiveRoutes.auth`,
//  `TokenAuthService`, and `AccessControlService`:
//
//    1. A Bearer JWT issued to an enrolled device must NOT satisfy `.password` enrollment
//       proof. Treating any non-nil principal as `.password` let a compromised device mint
//       independent devices (surviving its own revocation and bypassing token-only mode).
//    2. Rejected or expired `enrollment_code` attempts must be recorded against
//       `AccessControlService` so brute-forcing enrollment codes hits the blocklist.

import BBAuth
import BBCore
import BBHTTPAPI
import BBHandlers
import BBSettings
import BBTestHTTP
import BBTestSupport
import Foundation
import Testing

@Suite("Auth enrollment security")
struct AuthEnrollmentSecurityTests {

  private static let password = "correct-horse-battery-staple"

  private struct Context: TokenAuthProviding, AccessControlProviding {
    let tokenAuth: TokenAuthService
    let accessControl: AccessControlService
  }

  private func makeAccessControl(threshold: Int = 3) -> AccessControlService {
    AccessControlService(
      policy: AccessControlPolicy(perClientThreshold: threshold),
      trust: ProxyTrustPolicy(
        trustedProxies: [], permanentAllowlist: [], honorForwardedFor: false)
    )
  }

  private func withAuthServer(
    mode: AuthMode = .both,
    accessControl: AccessControlService,
    _ body: (Int, TokenAuthService) async throws -> Void
  ) async throws {
    let tokenAuth = TokenAuthService(
      configuration: TokenAuthConfiguration(mode: mode, allowsPasswordEnrollment: true),
      secrets: InMemorySecretStore()
    )
    var registry = TestHTTPServer.registry()
    AuthHandlers.register(
      into: &registry, context: Context(tokenAuth: tokenAuth, accessControl: accessControl))

    let digest = PasswordDigest(SecureString(Self.password))
    let chain = await tokenAuth.chain { digest }
    let stage = AuthenticationStage(chain: chain, accessControl: accessControl)

    try await TestHTTPServer.run(
      registry: registry,
      groups: [AdditiveRoutes.auth],
      authentication: stage
    ) { port in
      try await body(port, tokenAuth)
    }
  }

  private func postJSON(
    port: Int, path: String, body: [String: Any], headers: [String: String] = [:]
  ) async throws -> (status: Int, body: JSONValue?) {
    let data = try JSONSerialization.data(withJSONObject: body)
    var requestHeaders = headers
    requestHeaders["Content-Type"] = "application/json"
    let response = try await TestHTTPServer.send(
      port: port, method: "POST", path: path, headers: requestHeaders, body: data)
    return (response.status, response.body)
  }

  @Test("A Bearer JWT cannot be used as password proof to enroll a new device")
  func bearerTokenCannotEnrollNewDevice() async throws {
    let accessControl = makeAccessControl()
    try await withAuthServer(mode: .both, accessControl: accessControl) { port, tokenAuth in
      // Positive control: server password enrolls Device A.
      let enrolled = try await postJSON(
        port: port,
        path: "/api/v2/auth/register?password=\(Self.password)",
        body: ["device_name": "Phone A", "platform": "android"])
      #expect(enrolled.status == 200)
      let clientID = try #require(enrolled.body?["data"]?["client_id"]?.stringValue)
      let clientSecret = try #require(enrolled.body?["data"]?["client_secret"]?.stringValue)

      // Exchange Device A's credentials for a Bearer access token.
      let tokenResponse = try await postJSON(
        port: port,
        path: "/api/v2/auth/token",
        body: [
          "grant_type": "client_credentials",
          "client_id": clientID,
          "client_secret": clientSecret,
        ])
      #expect(tokenResponse.status == 200)
      let accessToken = try #require(tokenResponse.body?["data"]?["access_token"]?.stringValue)

      // Attempt to enroll Device B using Device A's Bearer JWT and no enrollment code.
      let escalated = try await postJSON(
        port: port,
        path: "/api/v2/auth/register",
        body: ["device_name": "Rogue Device", "platform": "ios"],
        headers: ["Authorization": "Bearer \(accessToken)"])
      #expect(escalated.status == 401)
      #expect(try await tokenAuth.devices().count == 1)
    }
  }

  @Test("Rejected enrollment codes count against AccessControl and trigger lockout")
  func rejectedEnrollmentCodesAreCountedAndBlocked() async throws {
    let accessControl = makeAccessControl(threshold: 3)
    try await withAuthServer(mode: .token, accessControl: accessControl) { port, tokenAuth in
      let validCode = try await tokenAuth.issueEnrollmentCode()

      for attempt in 1...3 {
        let response = try await postJSON(
          port: port,
          path: "/api/v2/auth/register",
          body: ["device_name": "Guesser \(attempt)", "enrollment_code": "WRONGCOD"])
        #expect(response.status == 401)
      }

      // After 3 rejected codes, the IP is blocked even with a valid enrollment code.
      let blocked = try await postJSON(
        port: port,
        path: "/api/v2/auth/register",
        body: ["device_name": "Legit Device", "enrollment_code": validCode.value])
      #expect(blocked.status == 401)
      #expect(try await tokenAuth.devices().isEmpty)

      // Unblocking restores enrollment with the valid code (positive control).
      await accessControl.unblock(address: "127.0.0.1")
      let allowed = try await postJSON(
        port: port,
        path: "/api/v2/auth/register",
        body: ["device_name": "Legit Device", "enrollment_code": validCode.value])
      #expect(allowed.status == 200)
      #expect(try await tokenAuth.devices().count == 1)
    }
  }
}
