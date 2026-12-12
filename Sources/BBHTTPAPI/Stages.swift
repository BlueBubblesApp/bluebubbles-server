//  Stages
//  The request pipeline, in the order the reference runs it.
//
//  Order is: Metrics -> Error -> Auth -> [License] -> [PrivateAPI] -> [Gates] -> validator ->
//  controller. The gates (`RouteGateStage`) are this server's; the reference has no stage for
//  them.
//  It matters that Error sits OUTSIDE Auth: an auth rejection has to come back as the JSON
//  envelope, not as a framework-generated 401 body, because clients parse the envelope.
//  The reference's Log stage is not a stage here: the access line is written by
//  `HTTPAPIBuilder.dispatch` on the way out, once the status is known.
//
//  Access control wraps auth rather than replacing it. The ordering is deliberate: a
//  blocked client is rejected before the password comparison runs, so a brute-force attempt
//  costs nothing after the block lands.
//
//  See `.claude/docs/api.md` and `docs/AUTH.md`.

import BBAuth
import BBCore
import BBLicenseModel
import Foundation
import Logging

// MARK: - Authentication stage

package struct AuthenticationStage: Sendable {

  private let chain: AuthenticationChain
  /// The sequence both transports share: identify, admit, settle. This stage is the HTTP
  /// caller of it, and says only what HTTP answers.
  private let gate: AuthenticationGate
  /// The 401's `error.message` when no credential was presented. The server's chain says
  /// what v1 clients have always read; the MCP stage names its own credential.
  private let missingCredential: String
  private let logger: Logger

  /// - Parameter auditor: Told about every refusal. Optional because the stage is built in
  ///   tests with nothing behind it; production wires the audit log.
  package init(
    chain: AuthenticationChain,
    accessControl: AccessControlService,
    auditor: (any AuthenticationAuditing)? = nil,
    missingCredential: String = "Missing server password!",
    logger: Logger = Logger(label: "bluebubbles.http.auth")
  ) {
    self.chain = chain
    self.gate = AuthenticationGate(accessControl: accessControl, auditor: auditor, transport: .http)
    self.missingCredential = missingCredential
    self.logger = logger
  }

  /// The caller as the gate sees it. The route is the template, for the reason `auditPath`
  /// gives, and the identity is whatever `admit` resolved.
  private func caller(_ context: APIRequestContext) -> AuthenticationGate.Caller {
    AuthenticationGate.Caller(
      identity: context.identity, peerAddress: context.peerAddress, route: context.auditPath)
  }

  // There is deliberately no `authenticate(_:)` convenience combining the two calls below.
  //
  // `HTTPAPIBuilder.dispatch` runs `admit` for EVERY route and `verifyCredential` only for the
  // ones that take a credential, which is the ordering that puts `.unauthenticated` routes
  // behind the blocklist. A wrapper that did both is a wrapper someone reaches for on the next
  // route, and reaching for it is how `GET /` came to serve a blocked address.

  /// Resolves who is calling and applies the blocklist and rate limiter.
  ///
  /// Split out from the credential check because the two halves are optional in different
  /// ways. A route marked `.optionalAuthentication` deliberately tolerates a caller with no
  /// credential (that is what enrollment means) but it must NOT tolerate a caller the
  /// access controller has blocked. Running both halves under one `try?` let a blocked
  /// address keep guessing the server password against `auth/register` for as long as it
  /// liked, with every guess counted and none of them enforced.
  ///
  /// What it refuses is `.blocked` and only `.blocked`. Global throttling is advisory; see
  /// `AccessDecision.refusesBeforeCredential`.
  package func admit(_ context: inout APIRequestContext) async throws {
    let caller = await gate.identify(
      peerAddress: context.peerAddress,
      forwardedFor: context.header("X-Forwarded-For"),
      route: context.auditPath
    )
    context.identity = caller.identity

    guard await gate.admit(caller) else {
      // 401, not 403 or 429. A blocked caller gets the same response as a wrong
      // password: telling an attacker their guessing is being counted is free
      // information, and clients do not expect a 429 from the auth path.
      // No path here or below: `context.path` is the resolved path, which on a handle
      // route is a phone number. The access line carries the route template.
      logger.debug(
        "Rejected a request from a blocked client",
        metadata: ["client": .string(context.peerAddress ?? "-")])
      throw Unauthorized()
    }
  }

  /// Checks the presented credential and records the attempt.
  ///
  /// Reads `context.identity`, so `admit` runs first: it is what resolves the identity a
  /// failure is counted against.
  package func verifyCredential(_ context: inout APIRequestContext) async throws {
    let presentation = CredentialPresentation(
      queryParameters: context.queryParameters,
      authorizationHeader: context.header("Authorization"),
      // The resolved client where access control named one, the peer otherwise. A scheme
      // that records where its credential was used wants the client, not the tunnel.
      clientAddress: context.auditClientAddress,
      path: context.path
    )

    let outcome = await chain.authenticate(presentation)
    // Counted and audited by the HTTP rules: a missing credential is a probe and is not
    // counted, and a server fault is neither counted nor audited. See `AttemptRules`.
    await gate.settle(outcome, for: caller(context), under: .http)

    switch outcome {
    case .authenticated(let principal):
      context.principal = principal

    case .noCredential:
      logger.debug(
        "Request without a credential",
        metadata: ["client": .string(context.peerAddress ?? "-")])
      throw Unauthorized(missingCredential)

    case .failed(let failure):
      // The one line a wrong password writes. Whether it also counts toward a block is
      // the access controller's decision, and that is logged when the block lands.
      logger.debug(
        "Rejected a credential",
        metadata: [
          "reason": .string(failure.code),
          "client": .string(context.peerAddress ?? "-"),
        ])
      if let reason = failure.serverFault {
        // The server's fault, so it reports as one, and does not count against the
        // client, who did nothing wrong.
        throw ServerError(reason)
      }
      throw Unauthorized()
    }
  }

  /// Scope enforcement, run from the route's metadata rather than as its own middleware.
  ///
  /// A no-op under the default `auth_mode = password`: that principal holds every scope.
  package func authorize(_ context: APIRequestContext, scope: Scope) throws {
    guard let principal = context.principal else { throw Unauthorized() }
    guard principal.hasScope(scope) else {
      gate.record(.scopeRefused(scope: scope.rawValue), for: caller(context))
      throw Forbidden("This credential is not permitted to \(scope.rawValue)")
    }
  }
}

// MARK: - Private API stage

/// Gate for routes that cannot work without the helper.
///
/// Note the response: HTTP 500 with `iMessage Error` and the exact message the current
/// middleware emits. A 503 would be more correct and would break clients that branch on the
/// message text, so it stays a 500.
package struct PrivateAPIStage: Sendable {

  private let isConnected: @Sendable () async -> Bool

  package init(isConnected: @escaping @Sendable () async -> Bool) {
    self.isConnected = isConnected
  }

  package func check() async throws {
    guard await isConnected() else {
      throw IMessageError.helperUnavailable()
    }
  }
}

/// Refuses a route that declares `.chatDatabase` when the message database cannot be read.
///
/// Shaped like `PrivateAPIStage`, and for the same reason: Full Disk Access is granted while
/// the server runs, so the answer is asked per request. What "readable" means and the refusal
/// are the composer's (`HandlerRegistry.register(_:reading:_:)`'s side, in `BBHandlers`): this
/// module cannot name the interfaces, and throws whatever the check throws.
///
/// **No default.** The builder takes one explicitly, so a composition that forgot it fails to
/// compile rather than handing a handler interfaces that are not there.
package struct ChatDatabaseStage: Sendable {

  private let check: @Sendable () async throws -> Void

  /// - Parameter check: Returns when `chat.db` is readable; throws the refusal when not.
  package init(check: @escaping @Sendable () async throws -> Void) {
    self.check = check
  }

  package func check(_ requirements: RouteRequirements) async throws {
    guard requirements.contains(.chatDatabase) else { return }
    try await check()
  }
}

/// Refuses a route whose declared `RouteGate` is closed.
///
/// Shaped like `PrivateAPIStage`: a switch can be flipped while the server runs, so each gate
/// is evaluated per request rather than captured when the router is built. What a gate means
/// is the composer's (`RouteGates` in `BBHandlers`), and so is the refusal: it throws
/// whatever the gate's own error is, and the renderer answers it as it would the same throw
/// from a handler.
///
/// **No default.** The builder takes one explicitly, so a composition that forgot it fails
/// to compile rather than serving every gated route open.
package struct RouteGateStage: Sendable {

  private let evaluate: @Sendable (RouteGate) async throws -> Void

  /// - Parameter evaluate: Returns when `gate` is open; throws the refusal when it is not.
  package init(evaluate: @escaping @Sendable (RouteGate) async throws -> Void) {
    self.evaluate = evaluate
  }

  /// Each gate in order, stopping at the first that is closed: a route behind two switches
  /// names the outer one when both are off.
  package func check(_ gates: [RouteGate]) async throws {
    for gate in gates {
      try await evaluate(gate)
    }
  }
}

/// Refuses a route whose declared tier this server's license does not satisfy.
///
/// Shaped like `PrivateAPIStage` above and for the same reason: the answer changes while the
/// server runs — a key is entered, a subscription lapses, a refresh succeeds — so the status is
/// resolved at call time rather than captured once at construction.
///
/// **No I/O.** The closure reads an already-verified in-memory value. A license check that
/// could block or fail on the request path would put every gated request behind the network,
/// which is exactly what the token design exists to avoid.
///
/// **Absent, not disabled.** A composition with no licensing subsystem passes `.unenforced`,
/// and then nothing is gated at all — rather than a stand-in status that claims to be a
/// license and is not.
///
/// **A refusal is reported before it is thrown.** The 402 tells the client; the auditor is
/// the second reader of the same fact and the one whose record leaves the machine, so it
/// gets the route TEMPLATE and the resolved client address, the way `AuthenticationStage`
/// reports a refused credential, and never the resolved path.
package struct LicenseStage: Sendable {

  private let status: (@Sendable () async -> LicenseStatus)?
  private let auditor: (any LicenseRefusalAuditing)?

  package init(
    status: (@Sendable () async -> LicenseStatus)?,
    auditor: (any LicenseRefusalAuditing)? = nil
  ) {
    self.status = status
    self.auditor = auditor
  }

  /// No licensing subsystem composed. Every route is free surface.
  package static let unenforced = LicenseStage(status: nil)

  /// Returns immediately when the route declares no tier, which is the overwhelming majority
  /// of the table and the entire v1 surface.
  package func check(_ floor: SubscriptionTier?, context: APIRequestContext) async throws {
    guard let floor, let status else { return }
    let current = await status()
    guard let refusal = current.refusal(forRequired: floor) else { return }
    auditor?.record(
      LicenseRefusalRecord(
        refusal: refusal, required: floor, held: current.tier,
        clientAddress: context.auditClientAddress, route: context.auditPath))
    throw PaymentRequired(refusal: refusal, required: floor, held: current.tier)
  }
}

/// A gated route refused for want of a subscription, as the stage reports it.
///
/// Declared here rather than in the audit module for the reason `RequestAuditRecord` is: this
/// module may not import `BBAudit`, so it describes the fact in its own vocabulary and the
/// composition root translates.
package struct LicenseRefusalRecord: Sendable, Equatable {
  package let refusal: LicenseRefusal
  package let required: SubscriptionTier
  /// The tier this server holds, or nil when it holds no entitlement at all.
  package let held: SubscriptionTier?
  /// The resolved client address, or nil when nothing identified the caller.
  package let clientAddress: String?
  /// The route template. Never the resolved path; see `APIRequestContext.auditPath`.
  package let route: String

  package init(
    refusal: LicenseRefusal, required: SubscriptionTier, held: SubscriptionTier?,
    clientAddress: String?, route: String
  ) {
    self.refusal = refusal
    self.required = required
    self.held = held
    self.clientAddress = clientAddress
    self.route = route
  }
}

package protocol LicenseRefusalAuditing: Sendable {
  /// Returns at once; the implementation decides what, if anything, to keep.
  func record(_ record: LicenseRefusalRecord)
}
