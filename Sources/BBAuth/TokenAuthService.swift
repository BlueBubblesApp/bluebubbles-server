//  TokenAuthService
//  Assembling token auth: and, under the default, deliberately not assembling it.
//
//  This type exists mainly to make "off" a single, testable fact rather than a convention
//  spread across four places. With `auth_mode = password`:
//
//    - the auth routes are NOT registered, so they 404 like any unknown path rather than
//      401ing: the route table stays identical to the Node server's, which the parity
//      harness asserts by diff,
//    - no signing key is generated, so there is no new key material to protect,
//    - no device store is touched, so no enrollment state exists,
//    - `BearerTokenScheme` is not constructed, so a Bearer header is ignored rather than
//      evaluated.
//
//  Turning it on is one setting with no rebuild. Turning it off again is equally clean,
//  because `password` never stopped working.
//
//  See `docs/AUTH.md`.

import BBCore
import BBSettings
import Foundation
import Logging

/// What the composition root needs to know to wire auth up.
package struct TokenAuthConfiguration: Sendable {
  package var mode: AuthMode
  /// Whether enrollment may be authenticated with the server password.
  ///
  /// The low-friction default: the client already has the password from today's setup
  /// flow, so enrollment needs no new user-facing step. A user who would rather not type
  /// the password into a client uses an enrollment code instead.
  package var allowsPasswordEnrollment: Bool

  package init(mode: AuthMode = .password, allowsPasswordEnrollment: Bool = true) {
    self.mode = mode
    self.allowsPasswordEnrollment = allowsPasswordEnrollment
  }

  /// The shipping default.
  package static let dormant = TokenAuthConfiguration(mode: .password)

  /// Whether any of the token machinery should exist at all.
  package var isTokenAuthEnabled: Bool { mode != .password }
}

package actor TokenAuthService {

  private let configuration: TokenAuthConfiguration
  private let logger: Logger
  /// Nil under the default. Their absence IS the feature; see the file comment.
  private let registry: DeviceRegistry?
  private let issuer: TokenIssuer?
  private let keyProvider: KeychainSigningKeyProvider?

  package init(
    configuration: TokenAuthConfiguration = .dormant,
    secrets: (any SecretStore)? = nil,
    deviceStore: (any DeviceStoring)? = nil,
    clock: any BBClock = SystemClock(),
    logger: Logger = Logger(label: "bluebubbles.auth.token")
  ) {
    self.configuration = configuration
    self.logger = logger

    guard configuration.isTokenAuthEnabled, let secrets else {
      // Constructed as nothing. Not a disabled feature holding resources: an absent
      // one.
      self.registry = nil
      self.issuer = nil
      self.keyProvider = nil
      return
    }

    let provider = KeychainSigningKeyProvider(secrets: secrets)
    self.keyProvider = provider
    self.issuer = TokenIssuer(keyProvider: provider, clock: clock)
    self.registry = DeviceRegistry(
      store: deviceStore ?? InMemoryDeviceStore(), clock: clock, logger: logger
    )
  }

  package var isEnabled: Bool { configuration.isTokenAuthEnabled }
  package var mode: AuthMode { configuration.mode }

  /// Builds the authentication chain for the configured mode.
  package func chain(
    passwordProvider: @escaping @Sendable () async -> PasswordDigest?
  ) -> AuthenticationChain {
    guard let issuer, let registry, configuration.isTokenAuthEnabled else {
      // One scheme. BearerTokenScheme is not merely disabled here; it does not exist.
      return AuthenticationChain.forMode(.password, passwordProvider: passwordProvider)
    }
    return AuthenticationChain.forMode(
      configuration.mode,
      passwordProvider: passwordProvider,
      tokenScheme: BearerTokenScheme(issuer: issuer, registry: registry, logger: logger)
    )
  }

  // MARK: - Endpoints
  //
  // Each throws `.notEnabled` when off. That should be unreachable (the routes are not
  // registered) but a handler that answered anyway would silently undo the whole posture.

  package func issueEnrollmentCode() async throws -> EnrollmentCode {
    guard let registry else { throw EnrollmentError.notEnabled }
    return await registry.issueEnrollmentCode()
  }

  /// `POST /api/v1/auth/register`.
  ///
  /// Authenticated by either the server password or a one-time enrollment code: the caller
  /// has already established which, since the password check belongs to the existing
  /// scheme rather than being re-implemented here.
  package func enroll(
    name: String,
    platform: String,
    publicKey: Data? = nil,
    supportedCodecs: [String] = [],
    provenBy proof: EnrollmentProof
  ) async throws -> ClientCredentials {
    guard let registry else { throw EnrollmentError.notEnabled }

    // One of the two paths must have been satisfied. An enrollment endpoint is
    // necessarily reachable by an unenrolled caller, so this is the boundary.
    switch proof {
    case .enrollmentCode(let code):
      try await registry.consumeEnrollmentCode(code)
    case .password where configuration.allowsPasswordEnrollment:
      break
    case .password, .nothing:
      throw EnrollmentError.invalidEnrollmentCode
    }

    let result = try await registry.enroll(
      name: name,
      platform: platform,
      publicKey: publicKey,
      supportedCodecs: supportedCodecs
    )
    return result.credentials
  }

  /// `POST /api/v1/auth/token`: `grant_type=client_credentials`.
  package func issueToken(
    clientId: String,
    clientSecret: String
  ) async throws -> AccessTokenGrant {
    guard let registry, let issuer else { throw EnrollmentError.notEnabled }
    let device = try await registry.authenticate(
      clientId: clientId, clientSecret: clientSecret
    )
    return try await issuer.issue(for: device)
  }

  /// `POST /api/v1/auth/rotate`.
  package func rotateSecret(
    clientId: String,
    currentSecret: String,
    callerDeviceID: DeviceID? = nil
  ) async throws -> ClientCredentials {
    guard let registry else { throw EnrollmentError.notEnabled }
    return try await registry.rotateSecret(
      clientId: clientId, currentSecret: currentSecret, callerDeviceID: callerDeviceID)
  }

  /// `POST /api/v1/auth/revoke`.
  package func revoke(deviceID: DeviceID) async throws {
    guard let registry else { throw EnrollmentError.notEnabled }
    try await registry.revoke(id: deviceID)
  }

  /// The enrolled devices.
  ///
  /// NOTHING IN THE APP DRAWS THIS TODAY. It backed the sidebar's Devices page, which was
  /// wrong twice over: it read this list while what a client actually registers is a push
  /// token in the `device` table, and under `auth_mode = password` -- the default, and the
  /// only mode existing clients support -- there is no registry here at all, so the page
  /// answered "no devices" to every default install. That page now shows the push
  /// registrations and lives under Firebase. A screen for enrollments belongs with whatever
  /// turns token auth on, and does not exist yet.
  package func devices() async throws -> [EnrolledDevice] {
    guard let registry else { return [] }
    return try await registry.allDevices()
  }

  /// Whether a signing key has ever been created.
  ///
  /// Asserted by the default-off tests: a fresh install under `auth_mode = password` must
  /// have none, because generating one would create key material the user did not ask for
  /// and now has to protect.
  package func hasGeneratedSigningKey() async -> Bool {
    guard let keyProvider else { return false }
    return await keyProvider.hasKey()
  }
}

/// How a caller asking to enroll proved it may: a one-time code it sent, the server
/// password the auth chain already accepted, or neither.
package enum EnrollmentProof: Sendable, Equatable {
  case enrollmentCode(String)
  case password
  case nothing
}
