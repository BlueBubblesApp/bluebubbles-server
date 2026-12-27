//  DeviceRegistry
//  Enrolled devices: minting, rotating, revoking.
//
//  What this buys over the shared password: **revocation is deleting one row.** Today a
//  compromised device can only be locked out by changing the password for every device the
//  user owns, because there is no identity to revoke.
//
//  Dormant by default: nothing here is constructed under `auth_mode = password`, and no
//  table is created. See `docs/AUTH.md`.

import BBCore
import Foundation
import Logging

/// Storage for enrolled devices, behind a protocol so the registry can be exercised without
/// a database and so persistence can move later without touching the policy above it.
package protocol DeviceStoring: Sendable {
  func device(clientId: String) async throws -> EnrolledDevice?
  func allDevices() async throws -> [EnrolledDevice]
  func save(_ device: EnrolledDevice) async throws
}

/// In-memory storage. Used by tests, and by a server that has token auth on but has not yet
/// been given a persistent store.
package actor InMemoryDeviceStore: DeviceStoring {

  private var devices: [String: EnrolledDevice] = [:]

  package init() {}

  package func device(clientId: String) async throws -> EnrolledDevice? {
    devices[clientId]
  }

  package func allDevices() async throws -> [EnrolledDevice] {
    devices.values.sorted { $0.enrolledAt < $1.enrolledAt }
  }

  package func save(_ device: EnrolledDevice) async throws {
    devices[device.clientId] = device
  }
}

// MARK: - The registry

package actor DeviceRegistry {

  private let store: any DeviceStoring
  private let logger: Logger
  /// What "now" is for a code's expiry, an enrollment and a last-seen stamp. Injected so a
  /// test can let a code expire without waiting five minutes.
  private let clock: any BBClock
  /// Outstanding enrollment codes, keyed by their normalized value. In memory on purpose:
  /// they live five minutes, and a code that survives a server restart is a code that
  /// outlives the user's attention.
  private var enrollmentCodes: [String: EnrollmentCode] = [:]

  package init(
    store: any DeviceStoring = InMemoryDeviceStore(),
    clock: any BBClock = SystemClock(),
    logger: Logger = Logger(label: "bluebubbles.auth.devices")
  ) {
    self.store = store
    self.clock = clock
    self.logger = logger
  }

  // MARK: Enrollment codes

  /// Mints a code for the server UI to display.
  @discardableResult
  package func issueEnrollmentCode() -> EnrollmentCode {
    let now = clock.now
    purgeExpiredCodes(now: now)
    let code = EnrollmentCode.generate(now: now)
    enrollmentCodes[code.value] = code
    return code
  }

  /// Consumes a code. Single use: valid once, then gone whether or not enrollment succeeds
  /// afterwards: a code that could be retried is a code that can be brute-forced.
  func consumeEnrollmentCode(_ candidate: String) throws {
    let now = clock.now
    // Deliberately NOT purged first. A code that has expired is still a code we issued,
    // and saying so lets the user ask for another instead of wondering whether they
    // mistyped it. Purging first would collapse both cases into "invalid". Nothing is
    // leaked either way: the caller already holds a code we minted.
    let normalized = EnrollmentCode.normalize(candidate)

    // Scanned rather than looked up by key, so the comparison stays constant-time. A
    // dictionary lookup on the candidate would compare with `==` and leak the prefix.
    var matched: EnrollmentCode?
    for code in enrollmentCodes.values where code.matches(normalized) {
      matched = code
    }

    guard let matched else {
      // Bound the table here instead, since this is the path an attacker exercises.
      purgeExpiredCodes(now: now)
      throw EnrollmentError.invalidEnrollmentCode
    }
    // Consumed whether or not it turned out to be valid: a code that could be retried
    // is a code that can be brute-forced.
    enrollmentCodes.removeValue(forKey: matched.value)
    guard matched.isValid(at: now) else { throw EnrollmentError.enrollmentCodeExpired }
  }

  private func purgeExpiredCodes(now: Date) {
    enrollmentCodes = enrollmentCodes.filter { $0.value.isValid(at: now) }
  }

  // MARK: Enrollment

  /// Mints credentials for a device.
  ///
  /// The secret is returned here and never again: it is stored hashed, so the server
  /// itself cannot recover it. A client that loses it re-enrolls.
  package func enroll(
    name: String,
    platform: String,
    scopes: Set<Scope> = Scope.all,
    publicKey: Data? = nil,
    supportedCodecs: [String] = []
  ) async throws -> (credentials: ClientCredentials, device: EnrolledDevice) {
    let clientId = ClientSecret.generateIdentifier()
    let secret = ClientSecret.generate()

    let device = EnrolledDevice(
      id: DeviceID(UUID().uuidString),
      clientId: clientId,
      secret: try SecretHash.make(secret),
      name: name,
      platform: platform,
      // Everything by default, so enabling token auth breaks nothing. Read-only
      // clients become possible; they are not imposed.
      scopes: scopes,
      publicKey: publicKey,
      supportedCodecs: supportedCodecs,
      enrolledAt: clock.now
    )
    try await store.save(device)

    // The client id rather than the name: a device name is the one the person gave their
    // phone, and is usually their own. The id is what every later line about this device
    // carries anyway, so it is also the one that joins them up.
    logger.info(
      "Enrolled a device",
      metadata: [
        "clientId": .string(clientId),
        "platform": .string(platform),
      ])
    return (ClientCredentials(clientId: clientId, clientSecret: secret), device)
  }

  // MARK: Authentication

  /// Verifies a `client_credentials` grant.
  ///
  /// A revoked device is rejected distinctly from an unknown one *internally*: the caller
  /// collapses both before answering, since telling an attacker which client ids exist is
  /// free information.
  package func authenticate(
    clientId: String,
    clientSecret: String
  ) async throws -> EnrolledDevice {
    guard let device = try await store.device(clientId: clientId) else {
      // Still does the hashing work on a dummy value, so a request for an unknown
      // client id does not return measurably faster than one for a known id with a
      // wrong secret. Otherwise timing enumerates valid client ids.
      _ = SecretHash.dummy.verify(clientSecret)
      throw EnrollmentError.invalidClientCredentials
    }
    // Verify the secret BEFORE checking `isRevoked` so a revoked client id takes the same
    // scrypt time as an unknown or active one and cannot be distinguished by response latency.
    let valid = device.secret.verify(clientSecret)
    guard !device.isRevoked else { throw EnrollmentError.deviceRevoked }
    guard valid else { throw EnrollmentError.invalidClientCredentials }

    var seen = device
    seen.lastSeenAt = clock.now
    try await store.save(seen)
    return seen
  }

  /// Records that a device used a token, so a screen can say when it was last heard from.
  ///
  /// Rate-limited to one write a minute per device. This ran on EVERY authenticated request:
  /// a read of a row the caller had already loaded, then a SQLite write transaction, to move
  /// a timestamp nobody reads at sub-minute granularity. On a spinning disk that is an fsync
  /// per request, and a last-seen column is read as a relative time.
  ///
  /// Written when the stored value is older than the window, so a device that has been quiet
  /// still records its first request immediately.
  package func noteActivity(clientId: String) async {
    let now = clock.now
    guard var device = try? await store.device(clientId: clientId) else { return }
    if let seen = device.lastSeenAt, now.timeIntervalSince(seen) < Self.activityWriteInterval {
      return
    }
    device.lastSeenAt = now
    try? await store.save(device)
  }

  /// How stale `lastSeenAt` may get before another write is worth it.
  static let activityWriteInterval: TimeInterval = 60

  // MARK: Rotation and revocation

  /// Issues a new secret and invalidates the old one.
  ///
  /// Authenticated with the CURRENT secret, so a suspected leak does not require
  /// re-enrolling the device, which on a phone means the user finding the server UI again.
  /// When `callerDeviceID` is present (a Bearer-authenticated device), only that device's
  /// own `clientId` may be rotated.
  package func rotateSecret(
    clientId: String,
    currentSecret: String,
    callerDeviceID: DeviceID? = nil
  ) async throws -> ClientCredentials {
    if let callerDeviceID {
      let target = try await store.device(clientId: clientId)
      guard target?.id == callerDeviceID else {
        // Equalize timing with `authenticate` so probing another device's `clientId`
        // leaks neither existence nor revocation status.
        _ = SecretHash.dummy.verify(currentSecret)
        throw EnrollmentError.invalidClientCredentials
      }
    }
    var device = try await authenticate(clientId: clientId, clientSecret: currentSecret)

    let replacement = ClientSecret.generate()
    device.secret = try SecretHash.make(replacement)
    try await store.save(device)

    logger.info("Rotated a device secret", metadata: ["clientId": .string(device.clientId)])
    return ClientCredentials(clientId: clientId, clientSecret: replacement)
  }

  /// Revokes a device.
  ///
  /// Marked rather than deleted, so a screen can show that a device WAS revoked
  /// rather than having it silently vanish: a user who revokes the wrong phone should be
  /// able to see what they did.
  package func revoke(id: DeviceID) async throws {
    guard var device = try await allDevices().first(where: { $0.id == id }) else {
      throw EnrollmentError.unknownDevice
    }
    device.isRevoked = true
    try await store.save(device)
    logger.info("Revoked a device", metadata: ["clientId": .string(device.clientId)])
  }

  package func allDevices() async throws -> [EnrolledDevice] {
    try await store.allDevices()
  }

  package func device(clientId: String) async throws -> EnrolledDevice? {
    try await store.device(clientId: clientId)
  }

  /// Writes a modified device back.
  ///
  /// Narrow on purpose: scope changes are a real operation a devices screen will need,
  /// but they must go through the registry rather than letting callers reach the store.
  package func update(_ device: EnrolledDevice) async throws {
    try await store.save(device)
  }
}

extension SecretHash {
  /// A fixed hash to verify against when no device matched.
  ///
  /// Its only job is to make the work comparable; see the note in `authenticate`. Computed
  /// once because computing it per call would itself be a timing signal.
  static let dummy: SecretHash = {
    (try? SecretHash.make("bluebubbles-timing-equalizer"))
      ?? SecretHash(salt: Data(repeating: 0, count: 16), hash: Data(repeating: 0, count: 32))
  }()
}
