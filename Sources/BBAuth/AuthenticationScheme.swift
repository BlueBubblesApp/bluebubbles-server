//  AuthenticationScheme
//  Authentication as a chain of schemes rather than one middleware function.
//
//  The default configuration installs exactly one scheme (PasswordQueryScheme) and behaves
//  identically to the reference's AuthMiddleware. Everything else in BBAuth is dormant code
//  behind `auth_mode`, and the tests assert it stays that way: the token routes must 404
//  rather than 401, no key material may be generated, and a Bearer header must be IGNORED
//  rather than rejected.
//
//  See `docs/AUTH.md`.

import BBCore
import BBSettings
import Foundation

// `PasswordPolicy` lives in BBSettings so it can be attached to the `password` setting's own
// validator: the only place every write to a password passes through. Re-exported because it is
// conceptually part of the auth surface and callers import BBAuth for it.
@_exported import struct BBSettings.PasswordPolicy

// MARK: - Principal

package enum Scope: String, Sendable, CaseIterable, Codable {
  case messagesRead = "messages:read"
  case messagesWrite = "messages:write"
  case chatsWrite = "chats:write"
  case attachmentsRead = "attachments:read"
  case serverAdmin = "server:admin"
  /// Looking up contacts. Held by the password principal, which holds everything, and by an
  /// MCP access token that was granted it: the one scope a credential can be issued without.
  case contactsRead = "contacts:read"

  package static let all = Set(Scope.allCases)
}

package struct DeviceID: Hashable, Sendable, Codable {
  package let rawValue: String
  package init(_ rawValue: String) { self.rawValue = rawValue }
}

package struct AuthenticatedPrincipal: Sendable {
  /// nil for the shared-password principal, which has no device identity. That is the
  /// whole limitation token auth exists to fix, and why a leaked password today can only
  /// be revoked by changing it for everyone.
  package let deviceID: DeviceID?
  package let scopes: Set<Scope>
  package let schemeID: String

  package init(deviceID: DeviceID?, scopes: Set<Scope>, schemeID: String) {
    self.deviceID = deviceID
    self.scopes = scopes
    self.schemeID = schemeID
  }

  package func hasScope(_ scope: Scope) -> Bool { scopes.contains(scope) }
}

// MARK: - Credential presentation

/// What a scheme is handed. Kept transport-agnostic so the socket handshake can authenticate
/// through the same chain as HTTP: today the two have separate, subtly different code paths.
package struct CredentialPresentation: Sendable {
  package let queryParameters: [String: String]
  package let authorizationHeader: String?
  package let clientAddress: String?
  package let path: String

  package init(
    queryParameters: [String: String] = [:],
    authorizationHeader: String? = nil,
    clientAddress: String? = nil,
    path: String = ""
  ) {
    self.queryParameters = queryParameters
    self.authorizationHeader = authorizationHeader
    self.clientAddress = clientAddress
    self.path = path
  }
}

package protocol AuthenticationScheme: Sendable {
  var id: String { get }
  /// Returns nil when this scheme finds no credential of its kind, which passes the
  /// request to the next scheme. Throwing means a credential was PRESENT and WRONG: the
  /// distinction the rate limiter counts on, since a missing credential is not an attempt.
  func authenticate(_ presentation: CredentialPresentation) async throws -> AuthenticatedPrincipal?
}

package enum AuthenticationFailure: BBError, Equatable {
  /// A credential was supplied and did not match. Counts against the rate limiter.
  case invalidCredential
  /// No password is configured server-side. A server misconfiguration, not a client one,
  /// so it must NOT count against the client.
  case serverMisconfigured(String)
  /// The server could not check the credential: something it reads to decide, such as the
  /// device registry, failed. The client may be right, so it must NOT count against them;
  /// counting it would block every token client for as long as a store is unreadable. The
  /// cause is logged where it happened and never sent to the client.
  case unavailable
  case expired
  case revoked

  /// Whether this failure should increment the client's failure counter.
  package var countsAsAttempt: Bool {
    switch self {
    case .invalidCredential, .expired, .revoked: true
    case .serverMisconfigured, .unavailable: false
    }
  }

  /// What a failure that is the SERVER's fault says to the client, or nil for the client's
  /// own. Projected as a server error rather than as `Unauthorized`.
  package var serverFault: String? {
    switch self {
    case .serverMisconfigured(let reason): reason
    case .unavailable: "The server could not check this credential. Try again shortly."
    case .invalidCredential, .expired, .revoked: nil
    }
  }
}

// MARK: - Password (default)

/// The shipping scheme: `?guid=` / `?password=` / `?token=`, or an Authorization header.
///
/// Two changes from the reference's middleware, neither observable to a client:
///   - Comparison is constant-time against a Keychain-held SecureString, replacing
///     `safeTrim(a) !== safeTrim(b)` which leaks length and prefix through timing.
///   - `Authorization: Bearer <password>` and `Authorization: Basic` are accepted, so a
///     client can stop putting the password in a URL that lands in tunnel and proxy logs.
///     Query params keep working unchanged; nothing is forced onto the header.
package struct PasswordQueryScheme: AuthenticationScheme {

  package let id = "password"

  private let passwordProvider: @Sendable () async -> PasswordDigest?

  package init(passwordProvider: @escaping @Sendable () async -> PasswordDigest?) {
    self.passwordProvider = passwordProvider
  }

  /// Checked in this order, first present one wins. `guid` first is historical: it was
  /// the original name and predates there being a password at all.
  static let parameterNames = ["guid", "password", "token"]

  package func authenticate(
    _ presentation: CredentialPresentation
  ) async throws -> AuthenticatedPrincipal? {
    guard let supplied = Self.extractCredential(from: presentation) else {
      // No credential of our kind. Not a failure: the chain continues, and with only
      // this scheme installed the caller turns it into a 401.
      return nil
    }

    guard let password = await passwordProvider() else {
      // nil is specifically "the Keychain could not be read", distinct from the
      // unconfigured case below. Naming the Keychain matters: saying "database" for both
      // sends anyone debugging this at the wrong subsystem.
      throw AuthenticationFailure.serverMisconfigured(
        "The server password could not be read from the Keychain"
      )
    }
    guard !password.isEmpty else {
      throw AuthenticationFailure.serverMisconfigured(
        "No server password is configured"
      )
    }

    // Trimmed on both sides, matching safeTrim. Clients have shipped trailing
    // whitespace, so tightening this would lock them out.
    guard password.constantTimeEquals(supplied.trimmingCharacters(in: .whitespacesAndNewlines))
    else {
      throw AuthenticationFailure.invalidCredential
    }

    // The shared password grants everything. Scopes only become meaningful with
    // per-device credentials.
    return AuthenticatedPrincipal(deviceID: nil, scopes: Scope.all, schemeID: id)
  }

  static func extractCredential(from presentation: CredentialPresentation) -> String? {
    for name in parameterNames {
      if let value = presentation.queryParameters[name], !value.isEmpty {
        return value
      }
    }

    guard let header = presentation.authorizationHeader else { return nil }

    if let token = header.stripping(prefix: "Bearer "), !token.isEmpty {
      return token
    }
    if let encoded = header.stripping(prefix: "Basic "),
      let decoded = Data(base64Encoded: encoded),
      let pair = String(data: decoded, encoding: .utf8)
    {
      // Basic is `user:password`; the username is ignored, as clients send anything.
      //
      // `omittingEmptySubsequences: false`, which is not the default and is the whole point.
      // With the default, `"user:"` splits to `["user"]` and `.last` is the USERNAME, so a
      // Basic header carrying an empty password compared the username against the server
      // password — accepting `base64("thepassword:")`, and reading the wrong field on every
      // header of that shape. Never a false accept of a wrong credential, but not the parse
      // it reads as.
      //
      // Requiring exactly two components also refuses a header with no colon at all, which
      // is not a `user:password` pair and must not be taken as a bare password.
      let parts = pair.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2 else { return nil }
      return String(parts[1])
    }
    return nil
  }
}

extension String {
  fileprivate func stripping(prefix: String) -> String? {
    guard lowercased().hasPrefix(prefix.lowercased()) else { return nil }
    return String(dropFirst(prefix.count))
  }
}

// MARK: - Socket handshake

/// The socket accepts only `password` and `guid` (never `token`) and URL-decodes the value
/// first. Both differences from HTTP are real and shipped, so they are reproduced rather
/// than harmonized.
package struct SocketHandshakeScheme: AuthenticationScheme {

  package let id = "socket-handshake"

  private let inner: PasswordQueryScheme

  package init(passwordProvider: @escaping @Sendable () async -> PasswordDigest?) {
    self.inner = PasswordQueryScheme(passwordProvider: passwordProvider)
  }

  /// The path a socket credential is presented on, and recorded against.
  ///
  /// What a person reads in the failure list to tell a socket attempt from an API one, so the
  /// presentation and the access controller's record have to name the same one.
  package static let path = "/socket.io/"

  /// A socket credential as the chain is shown it, from a handshake query or from the string
  /// fields of a Socket.IO CONNECT `auth` object.
  ///
  /// Both carriers go through here so a credential reads the same whichever one brought it:
  /// a bearer token in `auth` was never seen while the CONNECT path built its own
  /// presentation. Normalized first, because handing the raw query straight to the chain
  /// would accept a `token` the socket has never accepted.
  package static func presentation(query: [String: String]) -> CredentialPresentation {
    CredentialPresentation(queryParameters: normalize(query: query), path: path)
  }

  /// Rewrites a handshake query into the credentials the socket actually accepts.
  ///
  /// Exposed as a static, and used by `presentation(query:)` as well as by this scheme, so
  /// the rule has ONE implementation, and it has to be the one that RUNS. If the transport
  /// hands the raw query to the HTTP chain instead, which accepts `token` and does not
  /// decode, a password containing an `@` or a space locks the user out of the socket while
  /// working fine over HTTP: close to undiagnosable from a client.
  package static func normalize(query: [String: String]) -> [String: String] {
    // A BEARER TOKEN passes through, and without this the socket could not authenticate at
    // all under `auth_mode = token`.
    //
    // In that mode the chain holds only `BearerTokenScheme`, which reads `auth_token` or
    // `access_token`. Stripping everything but `password`/`guid` meant the chain was handed
    // an empty presentation, found no credential, and closed the session: no client could
    // open a socket on a token-mode server. The test named for this called the bearer scheme
    // directly with an `auth_token` and never touched this function or the transport, so it
    // passed throughout.
    //
    // Safe under the other modes rather than a widening of them: `password` mode's chain has
    // no scheme that reads these names, so a token presented there authenticates nothing,
    // exactly as before. What the header below says about `token` still holds — that is a
    // different, reference-era parameter name and it is still not accepted.
    for name in ["auth_token", "access_token"] {
      if let token = query[name], !token.isEmpty { return [name: token] }
    }

    guard let raw = query["password"] ?? query["guid"], !raw.isEmpty else { return [:] }

    // NOT decoded here. The transport parsed the raw query through
    // `QueryStringDecoder`, so this value has already been decoded exactly once.
    //
    // Decoding again is precisely the bug the reference has: it calls `decodeURI`
    // on a value engine.io has already decoded, and it corrupts any password containing
    // a literal `%` followed by two hex digits. The rule is that decoding happens once,
    // at the edge, and every layer above treats the value as opaque.
    return ["password": raw]
  }

  package func authenticate(
    _ presentation: CredentialPresentation
  ) async throws -> AuthenticatedPrincipal? {
    let normalized = Self.normalize(query: presentation.queryParameters)
    guard !normalized.isEmpty else { return nil }

    return try await inner.authenticate(
      CredentialPresentation(
        queryParameters: normalized,
        clientAddress: presentation.clientAddress,
        path: presentation.path
      )
    )
  }
}

// MARK: - The chain

// `AuthMode` is declared in BBSettings, not here.
//
// It has to be a `SettingValue` to be storable, and BBSettings cannot import BBAuth: the
// dependency runs the other way. Declaring it in both places compiled fine and then made
// every use site ambiguous the moment something imported both, which is exactly what the
// composition root does.
//
//   `password`: the default, and the only mode any shipping client needs.
//   `token`    : Bearer only.
//   `both`     : the migration path: accept either, and log which clients still use the
//                query param so a future decision has data behind it.

package struct AuthenticationChain: Sendable {

  private let schemes: [any AuthenticationScheme]

  package init(schemes: [any AuthenticationScheme]) {
    self.schemes = schemes
  }

  /// Builds the chain for a mode.
  ///
  /// Note what `password` produces: a one-element array. BearerTokenScheme is not
  /// constructed, so a Bearer header naming a real token is not evaluated: it falls
  /// through to PasswordQueryScheme, which treats it as a candidate password and fails.
  /// That is the intended behavior: the token system does not exist until it is enabled.
  package static func forMode(
    _ mode: AuthMode,
    passwordProvider: @escaping @Sendable () async -> PasswordDigest?,
    tokenScheme: (any AuthenticationScheme)? = nil
  ) -> AuthenticationChain {
    switch mode {
    case .password:
      AuthenticationChain(schemes: [PasswordQueryScheme(passwordProvider: passwordProvider)])
    case .token:
      AuthenticationChain(schemes: tokenScheme.map { [$0] } ?? [])
    case .both:
      AuthenticationChain(
        schemes: [tokenScheme, PasswordQueryScheme(passwordProvider: passwordProvider)]
          .compactMap { $0 }
      )
    }
  }

  /// Result of running the chain. `.noCredential` is distinct from `.failed` because only
  /// the latter counts against the rate limiter.
  package enum Outcome: Sendable {
    case authenticated(AuthenticatedPrincipal)
    case noCredential
    case failed(AuthenticationFailure)
  }

  package func authenticate(_ presentation: CredentialPresentation) async -> Outcome {
    var lastFailure: AuthenticationFailure?
    var serverFault: AuthenticationFailure?

    for scheme in schemes {
      do {
        if let principal = try await scheme.authenticate(presentation) {
          return .authenticated(principal)
        }
      } catch let failure as AuthenticationFailure {
        // Keep going: under `both`, a bad Bearer token should still let a valid
        // query-param password through rather than short-circuiting.
        lastFailure = failure
        if failure.serverFault != nil { serverFault = failure }
      } catch {
        // A scheme reports a wrong credential as an `AuthenticationFailure`, so anything
        // else is the server failing to check, and is not counted against the client.
        lastFailure = .unavailable
        serverFault = .unavailable
      }
    }

    // A scheme the server could not run outranks a rejection by another one. Under `both` a
    // Bearer token whose device could not be read falls through to the password scheme,
    // which rejects the token as a password; reporting that would count a server fault
    // against a client presenting a valid token.
    if let serverFault { return .failed(serverFault) }
    if let lastFailure { return .failed(lastFailure) }
    return .noCredential
  }
}

extension AuthenticationFailure {
  package var code: String {
    switch self {
    case .invalidCredential: "auth.invalid_credential"
    case .serverMisconfigured: "auth.server_misconfigured"
    case .unavailable: "auth.unavailable"
    case .expired: "auth.expired"
    case .revoked: "auth.revoked"
    }
  }

  package var domain: Subsystem { .auth }

  package var title: String { "A client could not authenticate" }

  package var body: String {
    switch self {
    case .invalidCredential: "The credential presented was not accepted."
    case .serverMisconfigured(let reason): reason
    case .unavailable: "The credential presented could not be checked."
    case .expired: "The credential presented has expired."
    case .revoked: "The credential presented has been revoked."
    }
  }
}
