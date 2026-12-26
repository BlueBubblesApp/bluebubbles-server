//  SecretStore
//  Secrets live in the Keychain; the database holds only a reference.
//
//  Why the Keychain rather than a tightly-permissioned file: the 2023 vulnerability report's
//  threat model is a malicious NON-PRIVILEGED process running AS THE SAME USER. File
//  permissions do not stop that: any process running as you can read your files. A Keychain
//  item does better, and since the move below it does so categorically rather than by
//  prompting.
//
//  THE DATA PROTECTION KEYCHAIN, with a fallback. `KeychainSecretStore` passes
//  `kSecUseDataProtectionKeychain` and falls back to the legacy store only when the
//  entitlement that authorizes it is absent.
//
//  What the data protection keychain buys, and it is not marginal:
//
//    1. **Access is by code signature, not by an ACL.** A process outside the access group is
//       REFUSED: the item does not exist for it. The legacy keychain merely PROMPTS, and a
//       user who clicks Allow has granted access for good. Measured: `security
//       find-generic-password`, which has no entitlement, can read a legacy item and cannot
//       see a data protection one.
//    2. **`kSecAttrAccessible` is honored.** The legacy keychain ignores it entirely, so
//       there `ThisDeviceOnly` buys nothing and `login.keychain-db` goes into a Time Machine
//       backup like any other file.
//    3. **A re-signed update reads silently**, because identity is team plus access group
//       rather than a per-binary code requirement that a rebuild invalidates.
//
//  What it costs, and why the fallback exists. `keychain-access-groups` is a RESTRICTED
//  entitlement: authorized only by an embedded provisioning profile, and only a bundle can
//  carry one. A release build has both; `swift build` and an ad-hoc dev bundle have neither.
//  Claiming the entitlement without a profile is not a soft failure: the kernel kills the
//  process at launch, which is why `Packaging/sign-app.sh` refuses to sign without one, and
//  why the headless CLI ships inside its own nested bundle rather than loose in
//  `Contents/MacOS`.
//
//  The two stores are separate and nothing moves items between them: an item a build without
//  the entitlement wrote to the legacy keychain is not read by one that has it. An unentitled
//  build gets `errSecMissingEntitlement` from a WRITE and `errSecItemNotFound` from a READ, so
//  a `get` whose process has no `keychain-access-groups` entitlement falls back to the legacy
//  store on not-found; an entitled build does not, because retrying against `login.keychain-db`
//  would hit a stale item with another binary's ACL and block indefinitely on a system access
//  prompt. See `withStore`.
//
//  See `distribution-docs/signing.md`.

import BBCore
import Foundation

#if canImport(Security)
  import Security
#endif

package protocol SecretStore: Sendable {
  func get(_ key: String) throws -> String?
  func set(_ key: String, value: String) throws
  func delete(_ key: String) throws
  /// Whether a secret exists, without reading it.
  ///
  /// Separate from `get` because reading is the expensive and user-visible half: on the
  /// legacy keychain it can raise an access panel, and on any store it materializes a
  /// secret into memory. A screen that only needs to say "a password is stored" should not
  /// pay either price, which is what lets the settings screen read a secret ON DEMAND
  /// rather than on every appearance.
  func contains(_ key: String) throws -> Bool
  /// Which store the secrets are in, RESOLVED: for the Keychain, after a call that proves it.
  ///
  /// A requirement rather than a cast to `KeychainSecretStore` at the call site, so the one
  /// place that asks (the Security page, through the container) holds the store as the
  /// protocol and a test's in-memory store answers for itself.
  func location() throws -> SecretStorageLocation
}

/// Where a `SecretStore` keeps what it is given.
package enum SecretStorageLocation: Sendable, Equatable {
  /// The data protection keychain: an item is reachable only by a binary signed into its
  /// access group, so another program running as the same user cannot read it.
  case dataProtectionKeychain
  /// The legacy file keychain, because this build lacks `keychain-access-groups`. Readable by
  /// any program the person clicks Allow for, and backed up like any other file.
  case legacyKeychain
  /// Not the Keychain: held in memory and gone with the process. Tests and Linux.
  case memory
}

extension SecretStore {
  /// The honest default: ask for the value and throw away everything but its presence.
  ///
  /// Correct for every store whose read is cheap and silent (`InMemorySecretStore`, the
  /// test fakes). `KeychainSecretStore` overrides it, because its read is neither.
  package func contains(_ key: String) throws -> Bool {
    try get(key) != nil
  }

  /// Not the Keychain, which is every store but `KeychainSecretStore`: the test fakes and
  /// `InMemorySecretStore`.
  package func location() throws -> SecretStorageLocation { .memory }
}

/// A secret held as bytes rather than as a String, with a constant-time comparison.
///
/// **What this provides, and what it does not.** It is not a memory-hygiene guarantee: Swift
/// Strings may persist in freed memory indefinitely, and "zeroes on deinit" is not a promise
/// this type keeps:
///
/// - `init(_ string:)` takes an ordinary String that is never zeroed, so the secret already
///   exists in unmanaged heap memory before this type sees it. So does anything
///   `unsafeStringValue()` hands back, and the byte array `constantTimeEquals` builds from a
///   candidate.
/// - The `deinit` loop is a dead store the optimizer is entitled to remove, which is exactly
///   why `memset_s` exists. It is kept because it costs nothing and may help; it is not
///   something to rely on.
///
/// What it does provide, and what every caller actually wants from it: a comparison that
/// does not short-circuit, and a type that makes materializing a secret as a String an
/// explicit, greppable act rather than the default.
///
/// `@unchecked` because `bytes` is a `var` only so `deinit` can overwrite it. It is written in
/// `init` and `deinit` alone, when no other reference to the object can exist, and only read
/// in between.
package final class SecureString: @unchecked Sendable {

  private var bytes: [UInt8]

  package init(_ string: String) {
    bytes = Array(string.utf8)
  }

  deinit {
    // Best effort, and no more than that: see the type's doc comment.
    for index in bytes.indices { bytes[index] = 0 }
  }

  package var isEmpty: Bool { bytes.isEmpty }

  package func withUnsafeBytes<R>(_ body: ([UInt8]) throws -> R) rethrows -> R {
    try body(bytes)
  }

  /// Escape hatch for APIs that demand a String. Every use is a place where the value can
  /// leak into an unmanaged allocation, so they should be few and deliberate.
  package func unsafeStringValue() -> String {
    String(decoding: bytes, as: UTF8.self)
  }

  /// Constant-time comparison. See `ConstantTime` for what it does and does not hide.
  package func constantTimeEquals(_ candidate: String) -> Bool {
    ConstantTime.equals(bytes, Array(candidate.utf8))
  }
}

#if canImport(Security)

  /// What a status from the data protection keychain means for the legacy one.
  ///
  /// Its own type so the rule is testable without a real Keychain on a real signature: the
  /// statuses are arguments, and `KeychainFallbackTests` pins all four combinations.
  enum KeychainFallback {

    /// Whether this process's own code signature is confirmed to hold
    /// `keychain-access-groups`.
    ///
    /// When confirmed, `errSecItemNotFound` from the data protection keychain is the final
    /// answer: retrying against the legacy file keychain can match a stale item owned by
    /// another binary and hang on a system access panel. When unknown (an unentitled build),
    /// a lookup still falls back because `SecItemCopyMatching` answers `errSecItemNotFound`
    /// rather than `errSecMissingEntitlement`.
    enum Entitlement: Equatable {
      case unknown
      case confirmed
    }

    struct Verdict: Equatable {
      /// Run the same operation against the legacy keychain.
      var retryOnLegacy: Bool
      /// Latch it: this process has no `keychain-access-groups`, so nothing should pay for
      /// the data protection attempt again.
      var entitlementIsMissing: Bool
    }

    /// - Parameters:
    ///   - status: what the data protection attempt returned.
    ///   - isLookup: whether the operation only READS an existing item; a delete has its
    ///     own rule, `deleteEverywhere`. A write must pass `false`:
    ///     `KeychainSecretStore.set` uses `errSecItemNotFound` from `SecItemUpdate` as its
    ///     own signal to insert, and reports the insert's status instead, so treating
    ///     not-found as a fallback there would write a second copy of a just-added item into
    ///     the legacy keychain.
    ///   - entitlement: whether the running binary's own entitlements confirm
    ///     `keychain-access-groups`.
    static func decide(
      status: OSStatus, isLookup: Bool, entitlement: Entitlement = .unknown
    ) -> Verdict {
      // Measured on an ad-hoc-signed build, which is what `swift build` and
      // `Tools/dev-bundle.sh` produce:
      //
      //     SecItemCopyMatching(dataProtection: true) -> -25300  errSecItemNotFound
      //     SecItemAdd(dataProtection: true)          -> -34018  errSecMissingEntitlement
      //
      // Only the write says "no entitlement". The read just says the item is not there —
      // truthfully, because it is in the legacy keychain, where this same process put it.
      if status == errSecMissingEntitlement {
        return Verdict(retryOnLegacy: true, entitlementIsMissing: true)
      }
      // NOT a latch. Not-found is no evidence about the entitlement, and treating it as
      // some would send an entitled build's writes to the legacy keychain for the rest of
      // the process on nothing more than a first read of a key nobody had ever set.
      // Skipped once the binary's own signature confirms `keychain-access-groups`, so an
      // entitled build never crosses into `login.keychain-db` on a missing item.
      if isLookup, status == errSecItemNotFound, entitlement == .unknown {
        return Verdict(retryOnLegacy: true, entitlementIsMissing: false)
      }
      // Anything else is a real failure and is the caller's to report. Retrying a locked or
      // refused keychain against a different store turns one diagnosable error into two.
      return Verdict(retryOnLegacy: false, entitlementIsMissing: false)
    }

    /// A delete runs against BOTH keychains, not the first one that answers. A key can be in
    /// both (an unentitled build wrote one, an entitled build the other), and `get` falls back
    /// to the legacy copy, so a delete that stopped early would bring the secret back.
    ///
    /// - Parameters:
    ///   - dataProtection: the delete against the data protection keychain, or nil when the
    ///     entitlement is already known to be missing.
    ///   - legacy: the delete against the legacy keychain. Always run, unless the data
    ///     protection keychain REFUSED (anything but success, not-found or a missing
    ///     entitlement), which is reported as it is for every other operation.
    /// - Returns: success when either store removed an item, not-found when neither held
    ///   one, or the first real failure; and whether the entitlement turned out missing.
    static func deleteEverywhere(
      dataProtection: (() -> OSStatus)?, legacy: () -> OSStatus
    ) -> (status: OSStatus, entitlementIsMissing: Bool) {
      var entitlementIsMissing = false
      var removedOne = false
      if let dataProtection {
        let status = dataProtection()
        switch status {
        case errSecSuccess: removedOne = true
        case errSecItemNotFound: break
        case errSecMissingEntitlement: entitlementIsMissing = true
        default: return (status, false)
        }
      }
      let legacyStatus = legacy()
      switch legacyStatus {
      case errSecSuccess: removedOne = true
      case errSecItemNotFound: break
      default: return (legacyStatus, entitlementIsMissing)
      }
      return (removedOne ? errSecSuccess : errSecItemNotFound, entitlementIsMissing)
    }
  }

  package struct KeychainSecretStore: SecretStore {

    private let service: String

    /// Set once, on the first call that discovers the entitlement is absent.
    private static let entitlementIsMissing = Locked(false)

    /// Whether this binary's own code signature carries `keychain-access-groups`.
    ///
    /// Checked once at first use: macOS refuses to launch a process claiming this restricted
    /// entitlement without an authorizing provisioning profile, so a running binary with a
    /// non-empty `keychain-access-groups` array is guaranteed to have the data protection
    /// keychain enabled.
    private static let hasDataProtectionEntitlement: Bool = {
      var selfCode: SecCode?
      guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else { return false }
      var staticCode: SecStaticCode?
      guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode
      else { return false }
      var info: CFDictionary?
      let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
      guard SecCodeCopySigningInformation(staticCode, flags, &info) == errSecSuccess,
        let dict = info as? [String: Any],
        let entitlements = dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
        let groups = entitlements["keychain-access-groups"] as? [String]
      else { return false }
      return !groups.isEmpty
    }()

    /// No default. Defaulting to the real service name, a caller that forgot to pass one
    /// would silently reach the live Keychain items — defeating the `BB_SUPPORT_DIRECTORY`
    /// isolation `ApplicationSupport` exists to provide, in exactly the place where a test
    /// would then be writing the user's own secrets.
    package init(service: String) {
      self.service = service
    }

    /// Whether this process is actually using the data protection keychain.
    ///
    /// False means the entitlement was absent and secrets are in the legacy keychain, which
    /// is expected for a development build and a defect for a release one.
    package static var usingDataProtection: Bool { !entitlementIsMissing.value }

    /// What `location()` resolved, kept for the life of the process: the entitlement cannot
    /// change under a running binary, so one probe answers for every later ask.
    private static let resolvedLocation = Locked<SecretStorageLocation?>(nil)

    /// The account the probe writes under this store's service. Its own key, so the probe
    /// exercises the path every secret takes without going near one.
    static let probeKey = "diagnostics.keychain_probe"

    /// Which keychain this process's secrets are in, after a write that proves it.
    ///
    /// `usingDataProtection` cannot answer on its own: it is a latch set by the first call
    /// that returns `errSecMissingEntitlement`, and only a WRITE returns that (a read of a
    /// missing item answers not-found on either build). Before such a write it says `true`,
    /// which on an unentitled build is the one wrong answer this exists to catch. So this
    /// stores a probe, reads it back and deletes it, then asks the latch; `check-keychain`
    /// and the Security page both come here, and neither can show the pre-write default.
    ///
    /// A latch already set answers at once with no probe. Otherwise the probe runs on the
    /// first call and its answer is kept. A probe that fails (a locked keychain) throws and
    /// keeps nothing, so the next ask tries again. Synchronous Keychain work: call it off the
    /// main actor.
    package func location() throws -> SecretStorageLocation {
      if let resolved = Self.resolvedLocation.value { return resolved }
      if Self.entitlementIsMissing.value { return Self.remember(.legacyKeychain) }

      // `try?`: the delete is cleanup of an item nothing reads, and a failure here leaves one
      // probe account behind, which the next probe overwrites.
      defer { try? delete(Self.probeKey) }
      let expected = UUID().uuidString
      try set(Self.probeKey, value: expected)
      guard try get(Self.probeKey) == expected else {
        throw KeychainProbeFailure.didNotRoundTrip
      }
      return Self.remember(Self.usingDataProtection ? .dataProtectionKeychain : .legacyKeychain)
    }

    private static func remember(_ location: SecretStorageLocation) -> SecretStorageLocation {
      resolvedLocation.withLock { $0 = location }
      return location
    }

    /// Clears the latch, so a test can exercise the data protection attempt itself. A test of
    /// the read path has to start unlatched: `CheckKeychain` writes its probe before reading
    /// it, so its write latches and its read skips the data protection keychain, the
    /// opposite of the app, which reads a password long before it writes one. What
    /// `location()` resolved goes with it, since that answer was read off the latch.
    static func resetEntitlementLatchForTesting() {
      entitlementIsMissing.withLock { $0 = false }
      resolvedLocation.withLock { $0 = nil }
    }

    private func query(_ key: String, dataProtection: Bool) -> [String: Any] {
      var query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: key,
      ]
      // The access GROUP is deliberately not specified. The entitlement names exactly one,
      // so a new item lands in it by default: naming it here would hardcode a team
      // identifier in source and break the moment the entitlement changed.
      if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
      return query
    }

    /// Runs `body` against the data protection keychain, falling back to the legacy one when
    /// the entitlement is absent, and (for a LOOKUP) when the item is not there: an unentitled
    /// build's read answers `errSecItemNotFound` rather than `errSecMissingEntitlement`, so
    /// without it a secret this process wrote to the legacy keychain reads back as absent.
    /// The statuses and why each does or does not latch are in `KeychainFallback.decide`.
    ///
    /// `set` passes `.write` and must: it uses `errSecItemNotFound` from `SecItemUpdate` as
    /// the signal to INSERT.
    /// Whether a keychain call reads an item or writes one.
    private enum Access {
      case lookup
      case write
    }

    private func withStore(
      _ key: String, for access: Access, _ body: ([String: Any]) -> OSStatus
    ) -> OSStatus {
      if !Self.entitlementIsMissing.value {
        let status = body(query(key, dataProtection: true))
        let entitlement: KeychainFallback.Entitlement =
          Self.hasDataProtectionEntitlement ? .confirmed : .unknown
        let verdict = KeychainFallback.decide(
          status: status, isLookup: access == .lookup, entitlement: entitlement)
        if verdict.entitlementIsMissing { Self.entitlementIsMissing.withLock { $0 = true } }
        guard verdict.retryOnLegacy else { return status }
      }
      return body(query(key, dataProtection: false))
    }

    /// Whether a secret exists, WITHOUT materializing it.
    ///
    /// Attributes only, deliberately: `kSecReturnData` on a legacy keychain item whose ACL
    /// does not already trust this binary raises the "BlueBubbles wants to use your
    /// confidential information" panel, and an ad-hoc rebuild invalidates that trust every
    /// time. This query does not, so the settings screen can say "a password is stored"
    /// on every appearance without a prompt, and read the value only when asked to.
    package func contains(_ key: String) throws -> Bool {
      var item: CFTypeRef?
      let status = withStore(key, for: .lookup) { base in
        var query = base
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, &item)
      }
      if status == errSecItemNotFound { return false }
      guard status == errSecSuccess else {
        throw SettingsError.keychainUnavailable(key: key, status: status)
      }
      return true
    }

    package func get(_ key: String) throws -> String? {
      var item: CFTypeRef?
      let status = withStore(key, for: .lookup) { base in
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, &item)
      }
      if status == errSecItemNotFound { return nil }
      guard status == errSecSuccess, let data = item as? Data else {
        throw SettingsError.keychainUnavailable(key: key, status: status)
      }
      return String(decoding: data, as: UTF8.self)
    }

    package func set(_ key: String, value: String) throws {
      guard let data = value.data(using: .utf8) else { return }

      let attributes: [String: Any] = [
        kSecValueData as String: data,
        // Honored by the data protection keychain, where the legacy keychain ignores it:
        // see the header. `ThisDeviceOnly` keeps the item from syncing, and a backup restored
        // onto another Mac does not bring it back.
        //
        // `AfterFirstUnlock`, not `WhenUnlocked`: `auto_lock_mac` means this server is
        // expected to keep running with the screen locked, and `WhenUnlocked` would make
        // every secret unreadable the moment it did.
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
      ]

      var addStatus: OSStatus = errSecSuccess
      let status = withStore(key, for: .write) { base in
        let updated = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        guard updated == errSecItemNotFound else { return updated }
        var insert = base
        insert.merge(attributes) { _, new in new }
        addStatus = SecItemAdd(insert as CFDictionary, nil)
        // Reported as the update's status so `withStore` can see a missing entitlement on
        // the insert path too, otherwise a first write would never trigger the fallback.
        return addStatus == errSecMissingEntitlement ? addStatus : updated
      }
      if status == errSecItemNotFound {
        guard addStatus == errSecSuccess else {
          throw SettingsError.keychainUnavailable(key: key, status: addStatus)
        }
      } else if status != errSecSuccess {
        throw SettingsError.keychainUnavailable(key: key, status: status)
      }
    }

    /// Deletes every item this store's service holds, in both keychains, whatever its key:
    /// the secret settings, the TLS pair, and anything a later version stored that this one
    /// does not know the name of. For a whole-installation reset only.
    ///
    /// Repeated until nothing matches, with a bound, because the legacy keychain's delete has
    /// been known to remove one matching item per call rather than all of them.
    package func deleteAll() throws {
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
      ]
      for _ in 0..<1_000 {
        let status = KeychainFallback.deleteEverywhere(
          dataProtection: Self.entitlementIsMissing.value
            ? nil
            : {
              var protected = query
              protected[kSecUseDataProtectionKeychain as String] = true
              return SecItemDelete(protected as CFDictionary)
            },
          legacy: { SecItemDelete(query as CFDictionary) })
        if status.entitlementIsMissing { Self.entitlementIsMissing.withLock { $0 = true } }
        switch status.status {
        case errSecSuccess: continue
        case errSecItemNotFound: return
        default: throw SettingsError.keychainUnavailable(key: "*", status: status.status)
        }
      }
    }

    package func delete(_ key: String) throws {
      let status = KeychainFallback.deleteEverywhere(
        dataProtection: Self.entitlementIsMissing.value
          ? nil : { SecItemDelete(query(key, dataProtection: true) as CFDictionary) },
        legacy: { SecItemDelete(query(key, dataProtection: false) as CFDictionary) })
      if status.entitlementIsMissing { Self.entitlementIsMissing.withLock { $0 = true } }
      guard status.status == errSecSuccess || status.status == errSecItemNotFound else {
        throw SettingsError.keychainUnavailable(key: key, status: status.status)
      }
    }
  }

#endif

/// The Keychain accepted the probe `KeychainSecretStore.location()` wrote and returned
/// something else, so neither keychain can be named as the one holding secrets.
package enum KeychainProbeFailure: BBError, CustomStringConvertible {
  case didNotRoundTrip

  package var code: String { "keychain.probe_mismatch" }
  package var domain: Subsystem { .settings }
  package var title: String { "The Keychain returned the wrong value" }
  package var body: String { "the Keychain accepted a write and returned something else" }
  /// `check-keychain` lets this reach ArgumentParser, which prints it.
  package var description: String { body }
}

/// In-memory store for tests and for Linux CI, where Security is unavailable.
///
/// Never used in the shipping app: the composition root builds a `KeychainSecretStore`.
package final class InMemorySecretStore: SecretStore, Sendable {

  private let storage: Locked<[String: String]>

  package init(seed: [String: String] = [:]) {
    storage = Locked(seed)
  }

  package func get(_ key: String) throws -> String? {
    storage.withLock { $0[key] }
  }

  package func contains(_ key: String) throws -> Bool {
    storage.withLock { $0[key] != nil }
  }

  package func set(_ key: String, value: String) throws {
    storage.withLock { $0[key] = value }
  }

  package func delete(_ key: String) throws {
    storage.withLock { $0[key] = nil }
  }
}
