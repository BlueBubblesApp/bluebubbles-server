//  AuthHandlers
//  The four token-auth endpoints.
//
//  Registered ONLY when `auth_mode` is not `password`. Under the default they are not merely
//  guarded: they are absent from the router, so they 404 like any unknown path. A 401 would
//  tell an attacker the endpoint exists, and it would make the route table differ from the
//  Node server's, which the parity harness diffs strictly.
//
//  See `docs/AUTH.md`.

import BBAuth
import BBEvents
import BBHTTPAPI
import BBInterfaces
import BBRouteContract
import BBSerialization
import Foundation

package enum AuthHandlers {

  /// Registers the four handlers. Called only when token auth is enabled.
  package static func register(
    into registry: inout HandlerRegistry,
    context: some TokenAuthProviding & AccessControlProviding
  ) {
    registry.register(.authRegister) { request in
      try await self.enroll(request, context: context)
    }
    registry.register(.authToken) { request in
      try await self.token(request, context: context)
    }
    registry.register(.authRotate) { request in
      try await self.rotate(request, context: context)
    }
    registry.register(.authRevoke) { request in
      try await self.revoke(request, context: context)
    }
  }

  /// `POST /api/v2/auth/register`.
  ///
  /// Reachable by an unenrolled caller by necessity (that is what enrollment means) so
  /// the credential check is the boundary, and it accepts exactly two things: the server
  /// password, or a one-time code.
  private static func enroll(
    _ request: APIRequestContext,
    context: some TokenAuthProviding & AccessControlProviding
  ) async throws -> RouteResult {
    let values = try request.values()
    let name = try values.require(AuthRegisterInput.device_name)
    let platform = try values.read(AuthRegisterInput.platform) ?? "unknown"

    // Only a principal authenticated by the server password counts as `.password` proof.
    // Treating any non-nil principal as `.password` would let an enrolled device's Bearer
    // token mint independent new devices (surviving revocation and bypassing token-only mode).
    let code = try values.read(AuthRegisterInput.enrollment_code)
    let proof: EnrollmentProof =
      if let code {
        .enrollmentCode(code)
      } else if request.principal?.schemeID == "password", request.principal?.deviceID == nil {
        .password
      } else {
        .nothing
      }

    // The one parser the socket handshake uses too. The stored list is the declared set
    // with `legacy-v1` in it, which every client can read by definition.
    let capabilities = TargetCapabilities.declared(
      codecs: try values.read(AuthRegisterInput.supportedCodecs),
      publicKey: try values.read(AuthRegisterInput.publicKey))

    // A refused or expired code is a 401 through `EnrollmentError+HTTP`, with the case's own
    // sentence: which of the two it was is the caller's to know, unlike on `token`.
    // Count rejected enrollment codes against access control here, for the same reason `token`
    // does: the code arrives in the JSON body on an `.optionalAuthentication` route, so the
    // middleware never sees the credential failure.
    do {
      let credentials = try await context.tokenAuth.enroll(
        name: name,
        platform: platform,
        publicKey: capabilities.publicKey,
        supportedCodecs: capabilities.supportedCodecs.map(\.rawValue).sorted(),
        provenBy: proof
      )
      // Returned once and never again: the secret is stored hashed, so the server
      // itself cannot reissue it. A client that loses it re-enrolls.
      return .encoded(TokenAuthService.serialize(credentials))
    } catch let error as EnrollmentError
      where error == .invalidEnrollmentCode || error == .enrollmentCodeExpired
    {
      await context.accessControl.recordFailure(
        request.identity, path: request.auditPath, reason: "enrollment code rejected",
        peerAddress: request.peerAddress
      )
      throw error
    }
  }

  /// `POST /api/v1/auth/token`: `grant_type=client_credentials`.
  private static func token(
    _ request: APIRequestContext,
    context: some TokenAuthProviding & AccessControlProviding
  ) async throws -> RouteResult {
    let values = try request.values()

    // OAuth 2.0 names the grant, and refusing an unknown one matters: a client sending
    // `password` should be told it is unsupported rather than silently handed a token.
    let grant = try values.read(AuthTokenInput.grant_type) ?? "client_credentials"
    guard grant == "client_credentials" else {
      throw BadRequest("unsupported grant_type: \(grant)")
    }
    guard let clientId = try values.read(AuthTokenInput.client_id),
      let clientSecret = try values.read(AuthTokenInput.client_secret)
    else {
      throw BadRequest("client_id and client_secret are required")
    }

    do {
      let grant = try await context.tokenAuth.issueToken(
        clientId: clientId, clientSecret: clientSecret
      )
      return .encoded(TokenAuthService.serialize(grant))
    } catch let rejection as EnrollmentError where rejection.isCredentialRejection {
      // ONLY a rejected credential. Anything else (the device store failing to read or save,
      // a missing signing key) is the server's failure and reaches the renderer as one: a
      // 401 would tell a client with good credentials it was wrong, and counting it would
      // put that client on the lockout for a fault it can neither cause nor fix.
      //
      // COUNTED, and it has to be counted here rather than by the middleware.
      //
      // This is the one route whose entire job is checking a credential, and its credential
      // is a `client_secret` in the BODY, which the auth chain (query parameters and the
      // Authorization header) cannot see. So the middleware admits the caller and this
      // handler decides, which left secret-guessing neither blocked nor counted: the
      // `Unauthorized` below is thrown past the stage that records failures.
      //
      // Recording it here puts this route on the same lockout as every other credential in
      // the server, against the same identity the middleware already resolved.
      // `auditPath`, like the middleware. The two auth routes carry no path parameter, so
      // this is the same string either way; it is spelled this way so that NO call site
      // reads `.path` for a failure record and the rule needs no exceptions to remember.
      await context.accessControl.recordFailure(
        request.identity, path: request.auditPath, reason: "client credential rejected",
        peerAddress: request.peerAddress
      )
      // Deliberately one message for every rejection. Distinguishing "unknown client"
      // from "wrong secret" enumerates valid client ids for free.
      throw Unauthorized("those credentials were not accepted")
    }
  }

  /// `POST /api/v1/auth/rotate`, authenticated with the CURRENT secret.
  private static func rotate(
    _ request: APIRequestContext,
    context: some TokenAuthProviding & AccessControlProviding
  ) async throws -> RouteResult {
    let values = try request.values()
    guard let clientId = try values.read(AuthRotateInput.client_id),
      let currentSecret = try values.read(AuthRotateInput.client_secret)
    else {
      throw BadRequest("client_id and client_secret are required")
    }

    do {
      let credentials = try await context.tokenAuth.rotateSecret(
        clientId: clientId,
        currentSecret: currentSecret,
        callerDeviceID: request.principal?.deviceID
      )
      return .encoded(TokenAuthService.serialize(credentials))
    } catch let rejection as EnrollmentError where rejection.isCredentialRejection {
      await context.accessControl.recordFailure(
        request.identity, path: request.auditPath, reason: "client credential rejected",
        peerAddress: request.peerAddress
      )
      throw Unauthorized("those credentials were not accepted")
    }
  }

  /// `POST /api/v1/auth/revoke`. Requires `server:admin`.
  private static func revoke(
    _ request: APIRequestContext,
    context: some TokenAuthProviding
  ) async throws -> RouteResult {
    let values = try request.values()
    guard let deviceID = try values.read(AuthRevokeInput.device_id) else {
      throw BadRequest("device_id is required")
    }
    try await context.tokenAuth.revoke(deviceID: DeviceID(deviceID))
    return .data(nil)
  }
}

extension EnrollmentError {
  /// Whether this is the CALLER's credential being refused, as opposed to the server failing
  /// to check it. Only these answer 401 on the token and rotate routes.
  fileprivate var isCredentialRejection: Bool {
    switch self {
    case .invalidClientCredentials, .deviceRevoked: true
    case .notEnabled, .invalidEnrollmentCode, .enrollmentCodeExpired, .unknownDevice: false
    }
  }
}
