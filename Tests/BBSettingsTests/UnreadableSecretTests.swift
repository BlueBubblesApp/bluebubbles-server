//  UnreadableSecretTests
//  A Keychain that CANNOT be read is not a Keychain with nothing in it, and the store has to
//  tell the two apart.
//
//  A `secret()` that swallows the read error and returns an empty `SecureString` leaves the
//  auth path unable to tell it from a password that was never set. A locked login keychain
//  (or a signature the item's ACL no longer trusts, which is what an ad-hoc rebuild
//  produces) is then reported to every client as "Failed to retrieve password from the
//  database", pointing at the wrong subsystem entirely. Worse, the swallowed read records
//  "there was nothing here before", so rolling back a failed write DELETES the existing
//  secret instead of restoring it.
//
//  `InMemorySecretStore` only ever succeeds, so it cannot write the failing case.
//  `UnreadableSecretStore` below is that missing fake: it throws
//  `errSecInteractionNotAllowed`, the status a locked keychain returns when there is no UI to
//  prompt with, and it can be switched back to succeeding, because a Keychain that fails, is
//  fixed, and fails again has to report the second time too.
//
//  The alert half has two traps of its own. The alert center is built AFTER the settings
//  store, so a failure during start-up (the one likeliest to matter) happens when there is
//  nowhere to report it yet and must be held and raised on attach. And `resolve` runs on the
//  authentication path, so without a per-key latch a locked Keychain raises once per request.
//
//  `RecordingAlerts.waitForErrors` waits for a COUNT rather than sleeping: the store
//  dispatches its raise into an unstructured `Task`, and a fixed sleep here passed in
//  isolation and failed under a full-suite run.

import BBCore
import BBDiagnostics
import BBPersistence
import BBSettings
import BBTestSupport
import Foundation
import GRDB
import Testing

/// A Keychain that refuses, which is what a locked login keychain or a signature the item's
/// ACL no longer trusts actually looks like from here.
///
/// `InMemorySecretStore` cannot express this (it only ever succeeds), so with it alone every
/// test agrees with code that swallows the error.
final class UnreadableSecretStore: SecretStore, @unchecked Sendable {

  /// `errSecInteractionNotAllowed`. The status a locked keychain returns with no UI to prompt.
  static let interactionNotAllowed: Int32 = -25308

  private let lock = NSLock()
  private var storage: [String: String] = [:]
  private var failing: Bool

  init(seed: [String: String] = [:], failing: Bool = true) {
    storage = seed
    self.failing = failing
  }

  func setFailing(_ value: Bool) {
    lock.lock()
    defer { lock.unlock() }
    failing = value
  }

  func get(_ key: String) throws -> String? {
    lock.lock()
    defer { lock.unlock() }
    if failing {
      throw SettingsError.keychainUnavailable(key: key, status: Self.interactionNotAllowed)
    }
    return storage[key]
  }

  func set(_ key: String, value: String) throws {
    lock.lock()
    defer { lock.unlock() }
    if failing {
      throw SettingsError.keychainUnavailable(key: key, status: Self.interactionNotAllowed)
    }
    storage[key] = value
  }

  func delete(_ key: String) throws {
    lock.lock()
    defer { lock.unlock() }
    storage[key] = nil
  }
}

@Suite("An unreadable Keychain is not an empty one")
struct UnreadableSecretTests {

  /// The regression that motivated all of this. `secret()` returned an empty `SecureString`
  /// for a Keychain that could not be read, which the auth path could not tell from a
  /// password that was never set, so a Keychain failure was reported to every client as
  /// "Failed to retrieve password from the database".
  @Test("A failed read gives nil, not an empty secret")
  func unreadableIsNotEmpty() async throws {
    let store = try await TestSettings.store(secrets: UnreadableSecretStore())
    #expect(await store.secret(Settings.password) == nil)
  }

  @Test("An unset secret still gives the declared default")
  func absentIsStillDefault() async throws {
    let store = try await TestSettings.store(secrets: InMemorySecretStore())
    let value = await store.secret(Settings.password)
    #expect(value != nil)
    #expect(value?.isEmpty == true)
  }

  // MARK: - Presence: what is known without reading

  /// The settings screen reads a secret only when the person asks it to, so what a secure
  /// field draws itself from until then is this — and it has to reach the same three-way
  /// verdict `readSecret` does, without materializing anything.
  ///
  /// The failure it is guarding against is the one at the top of this file wearing a
  /// different hat: a row that took "not stored" from a Keychain that had merely refused
  /// would show an empty password field, and the only control offering to do anything about
  /// that is Generate, which cannot be undone.

  @Test("A stored secret is present without being read")
  func presenceOfStored() async throws {
    let store = try await TestSettings.store(
      secrets: InMemorySecretStore(seed: ["password": "hunter2"]))
    #expect(await store.presence(ofSecretKey: Settings.password.key) == .stored(.persistedStore))
  }

  @Test("A secret that was never set is absent")
  func presenceOfAbsent() async throws {
    let store = try await TestSettings.store(secrets: InMemorySecretStore())
    #expect(await store.presence(ofSecretKey: Settings.password.key) == .absent)
  }

  /// NOT `.absent`, which is the whole point of the case existing.
  @Test("A Keychain that refuses is unreadable, not absent")
  func presenceOfUnreadable() async throws {
    let store = try await TestSettings.store(
      secrets: UnreadableSecretStore(seed: ["password": "hunter2"]))
    #expect(await store.presence(ofSecretKey: Settings.password.key) == .unreadable)
  }

  /// And it joins the set the settings screen consults, so a reveal that comes back empty
  /// can be reported as a refusal rather than as an empty value.
  @Test("A refused presence check marks the key unreadable and alerts")
  func presenceFailureAlerts() async throws {
    let store = try await TestSettings.store(
      secrets: UnreadableSecretStore(seed: ["password": "hunter2"]))
    let alerts = RecordingAlerts()
    await store.attachAlerts(alerts)

    #expect(await store.presence(ofSecretKey: Settings.password.key) == .unreadable)
    #expect(await store.unreadableSecretKeys.contains(Settings.password.key))
    #expect(try await alerts.waitForErrors(1).count == 1)
  }

  /// An override is in effect whatever the Keychain holds, and answering that must not cost
  /// a Keychain call — a password on the command line is readable from a store that is
  /// refusing everything.
  @Test("A command-line override is present without touching the Keychain")
  func presenceOfOverride() async throws {
    let store = try await TestSettings.store(
      secrets: UnreadableSecretStore(),
      commandLineValues: [Settings.password.key: "from-the-command-line"]
    )
    #expect(await store.presence(ofSecretKey: Settings.password.key) == .stored(.commandLine))
    #expect(await store.unreadableSecretKeys.isEmpty)
  }

  /// A secret genuinely set to the empty string is STORED, not absent. The two are
  /// different states — `remove` exists precisely because "configured, to nothing" and
  /// "never configured" are not the same row — so a reveal that comes back blank is not on
  /// its own evidence of anything going wrong.
  @Test("A secret set to the empty string is stored, not absent")
  func presenceOfEmptyValue() async throws {
    let store = try await TestSettings.store(secrets: InMemorySecretStore(seed: ["password": ""]))
    #expect(await store.presence(ofSecretKey: Settings.password.key) == .stored(.persistedStore))
  }

  @Test("A failed read raises a user-facing alert")
  func failureAlerts() async throws {
    let store = try await TestSettings.store(secrets: UnreadableSecretStore())
    let alerts = RecordingAlerts()
    await store.attachAlerts(alerts)

    _ = await store.secret(Settings.password)

    let raised = try await alerts.waitForErrors(1)
    #expect(raised.count == 1)
    #expect(raised.first?.code == "settings.keychain_unavailable")
    // Raised as itself, so the drawer files it under the settings domain.
    #expect(await alerts.alerts.first?.source.rawValue == "Settings")
  }

  /// The alert center is built after the settings store, so the failure likeliest to
  /// matter (one during start-up) happens when there is nowhere to report it yet.
  @Test("A failure before the alert center exists is raised on attach")
  func failureBeforeAttachIsHeld() async throws {
    let store = try await TestSettings.store(secrets: UnreadableSecretStore())
    _ = await store.secret(Settings.password)

    let alerts = RecordingAlerts()
    await store.attachAlerts(alerts)

    // No wait needed: `attachAlerts` drains inline, before it returns.
    #expect(await alerts.errors.count == 1)
  }

  /// `resolve` runs on the authentication path. Without the latch, a locked Keychain would
  /// raise once per request.
  @Test("Repeated failures on one key raise once")
  func repeatedFailuresCoalesce() async throws {
    let store = try await TestSettings.store(secrets: UnreadableSecretStore())
    let alerts = RecordingAlerts()
    await store.attachAlerts(alerts)

    for _ in 0..<10 { _ = await store.secret(Settings.password) }

    // Wait for the first, then confirm no second one follows it.
    #expect(try await alerts.waitForErrors(1).count == 1)
    try await Task.sleep(for: .milliseconds(50))
    #expect(await alerts.errors.count == 1)
    #expect(await store.unreadableSecretKeys.contains(Settings.password.key))
  }

  /// A Keychain that fails, is fixed, and fails again must report the second time too.
  @Test("A successful read re-arms the alert")
  func recoveryReArms() async throws {
    let secrets = UnreadableSecretStore(seed: ["password": "hunter2"])
    let store = try await TestSettings.store(secrets: secrets)
    let alerts = RecordingAlerts()
    await store.attachAlerts(alerts)

    _ = await store.secret(Settings.password)
    secrets.setFailing(false)
    #expect(await store.secret(Settings.password)?.unsafeStringValue() == "hunter2")
    #expect(await store.unreadableSecretKeys.isEmpty)

    secrets.setFailing(true)
    _ = await store.secret(Settings.password)

    #expect(try await alerts.waitForErrors(2).count == 2)
  }

  /// A swallowed read recorded "there was nothing here before", so rolling back a failed
  /// write DELETED the existing secret instead of restoring it.
  @Test("A write is refused when the previous value cannot be read")
  func writeRefusedOnUnreadableKeychain() async throws {
    let store = try await TestSettings.store(
      secrets: UnreadableSecretStore(seed: ["password": "original"]))

    await #expect(throws: SettingsError.self) {
      try await store.set(Settings.password, to: "replacement")
    }
  }
}
