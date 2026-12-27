//  SettingsStore
//  Typed, layered, transactional settings, behind one actor.
//
//  Three properties:
//    1. Values carry an explicit type tag, so nothing is inferred from the stored string.
//       (The Electron store infers: "1"/"0" become Bool and /^-?\d+$/ becomes Number, so a
//       numeric setting whose value happens to be 0 or 1 comes back as a boolean. See
//       `LegacyConfigMigration`.)
//    2. Sources are layered rather than flattened into the database. A CLI argument is
//       never WRITTEN to the DB.
//    3. Writes are transactional. A batch emits ONE change, so a single Save in the UI
//       cannot fire N cascading service restarts.
//
//  THE PARTS. This actor is the front: it serializes writes, holds the in-memory view of
//  what is stored, and owns every side effect a caller does not ask for (the change
//  broadcast, the audit record, the Keychain-failure alert and its queue). The work is in
//  three parts, each in its own file, split so a mistake in one cannot hide in the others:
//
//  - `SettingsResolver`: layer precedence, pure. Its cases are tested one by one, without
//    a database or a Keychain to stand up.
//  - `SettingsRepository`: the SQL over the `setting` table. The only GRDB this actor
//    would otherwise hold, and the reason a statement change touches one small file.
//  - `SecretSettings`: the Keychain, and the two-phase commit that keeps it in step with
//    the database. The rollback is the code whose bugs delete credentials, so it lives
//    where it can be read whole.
//
//  THE ACCESSORS, by what they answer. A LAYERED read takes the first layer that holds a
//  value (command line, config file, stored, declared default) and is what the server is
//  running with; a STORED read ignores the override layers and is for a step that amends
//  what is stored, since amending from a layered read would persist an override; a
//  PRESENCE read says whether there is a value without materializing it.
//
//  | Accessor | Kind | For |
//  |---|---|---|
//  | `get(_:)` | layered | A declared setting's value |
//  | `resolve(_:)` | layered | The value and the layer it came from |
//  | `secret(_:)` | layered | A declared secret as `SecureString`; nil when unreadable |
//  | `string(forKey:)` | layered | A manifest-declared key, as a string |
//  | `persistedValue(_:)` | stored | A declared setting's stored value, or nil |
//  | `hasValue(_:)` | presence | Whether any layer holds a value for a declared setting |
//  | `presence(ofSecretKey:)` | presence | A secret's state, without reading it |
//  | `unreadableSecretKeys` | presence | Keys whose last Keychain read failed |
//  | `write(as:_:)` | write | A batch, one change; returns what moved |
//  | `set(_:to:as:)` | write | One declared setting |
//  | `set(_:forKey:isSecret:as:)` | write | One manifest-declared key |
//  | `trySet(_:to:)` | write | One declared setting where nothing can catch a failure |
//  | `remove(forKey:)` | write | Deletes a manifest-declared key outright |
//  | `changes()` | observe | Every change from now on |
//
//  See `docs/agents/database.md`.

import BBCore
import BBDiagnostics
import BBPersistence
import Foundation
import Logging

package actor SettingsStore {

  /// One write or removal at a time, the rest queued in order behind it. See `write`. Every
  /// path that mutates the persisted layer takes this lane; `remove` is the second.
  private let writeLane = OneAtATime()

  private let repository: SettingsRepository
  private let secrets: SecretSettings
  private let resolver: SettingsResolver
  private let logger = Logger(label: "bluebubbles.settings")

  /// The persisted layer as it was last committed, read through on every access. Small
  /// enough to hold whole, and moved only after a transaction succeeds, so a failed one
  /// cannot leave a read reporting a value that is not stored.
  private var persisted: [String: StoredValue] = [:]

  /// Coalescing, because each element is a change rather than the state: a follower that
  /// has fallen behind is owed every key that moved, so what it has not read is merged into
  /// one change naming all of them. Keeping only the newest would lose the others, and
  /// keeping all of them would grow without bound behind a follower that stopped reading.
  private let changeFollowers = Broadcaster<SettingsChange>(
    .coalescing { pending, arrived in pending.merged(with: arrived) })

  /// Attached after construction, because the alert center is built later than storage is.
  /// Failures seen before it arrives are held in `pendingAlerts` and raised on attach, so a
  /// Keychain that is unreadable during start-up (the likeliest moment for it to be) is
  /// not the one case that goes unreported.
  private var alerts: (any AlertRaising)?
  private var pendingAlerts: [SettingsError] = []

  /// Told about every write that moved a value, and every removal, with the actor of the
  /// work in flight. Attached by the composition root; nil in tests and before wiring.
  private var auditObserver: (any SettingsWriteObserving)?

  /// Keys whose last Keychain read failed. Two jobs: it stops a per-request read from
  /// spawning a raise every time, and it lets a caller tell "this secret is empty" from
  /// "this secret could not be read", which otherwise look identical from the outside.
  private var unreadableSecrets: Set<String> = []
  /// `--set` and config-file values already reported as refused, so each is said once
  /// rather than on every read of the setting.
  private var reportedOverrides: Set<String> = []

  package init(
    database: AppDatabase,
    secrets: any SecretStore,
    configFileValues: [String: String] = [:],
    commandLineValues: [String: String] = [:]
  ) async throws {
    self.repository = SettingsRepository(database: database)
    self.secrets = SecretSettings(store: secrets)
    self.resolver = SettingsResolver(
      commandLineValues: commandLineValues, configFileValues: configFileValues)
    self.persisted = try await repository.loadAll()
  }

  // MARK: - Hooks

  /// Hands the store the audit log, which hears about every change from then on.
  ///
  /// A separate attachment from `attachAlerts` because the two are built at different
  /// moments and answer different questions: an alert says something went wrong, an audit
  /// record says something happened.
  package func attachAuditObserver(_ observer: (any SettingsWriteObserving)?) {
    auditObserver = observer
  }

  /// Hands the store somewhere to report to, and drains anything that failed before it existed.
  package func attachAlerts(_ alerts: any AlertRaising) async {
    self.alerts = alerts
    let pending = pendingAlerts
    pendingAlerts.removeAll()
    for error in pending { await alerts.raise(error, actions: []) }
  }

  /// Keys whose most recent Keychain read failed, for callers that must not present an
  /// unreadable secret as an unset one: the settings screen above all, where a password
  /// shown as blank invites the user to reset a password that was never actually lost.
  package var unreadableSecretKeys: Set<String> { unreadableSecrets }

  // MARK: - Reading

  /// A declared setting's value: the first layer that holds one.
  package func get<Value: SettingValue>(_ setting: Setting<Value>) -> Value {
    resolve(setting).value
  }

  package func resolve<Value: SettingValue>(_ setting: Setting<Value>) -> ResolvedSetting<Value> {
    let resolution = resolver.resolve(
      setting, stored: persisted[setting.key], readSecret: { readSecret(setting.key) })
    for observation in resolution.observations {
      log(observation, for: setting.key, as: Value.typeTag)
    }
    return resolution.resolved
  }

  /// Secrets are returned as `SecureString`, never as a plain String, so the caller has to
  /// opt in to materializing it.
  ///
  /// `nil` means the Keychain could not be read, and is deliberately NOT the same as the
  /// empty `SecureString` returned for a secret that is merely unset. The authentication
  /// path rejects both, but only one of them is the user's fault.
  package func secret(_ setting: Setting<String>) -> SecureString? {
    precondition(setting.isSecret, "\(setting.key) is not declared as a secret")
    return resolver.secret(setting, readSecret: { readSecret(setting.key) }).map {
      SecureString($0)
    }
  }

  /// The value STORED for a setting, ignoring the command line and the config file. Nil when
  /// nothing is stored, or when what is stored is not readable as the declared type.
  ///
  /// For a start-up step that amends what is stored rather than what this run was told: an
  /// amendment computed from `get` under a `--set` override would persist the override, which
  /// `write` exists to never do. Not for a secret, whose row carries no value.
  package func persistedValue<Value: SettingValue>(_ setting: Setting<Value>) -> Value? {
    precondition(!setting.isSecret, "\(setting.key) is a secret; its row holds no value")
    return persisted[setting.key]?.decoded(as: Value.self)
  }

  /// Whether ANY layer holds a value for a setting: an override, or a stored row. False only
  /// for a setting that has never been written and is not overridden, which is the state a
  /// one-time seed looks for.
  package func hasValue<Value: SettingValue>(_ setting: Setting<Value>) -> Bool {
    resolver.hasValue(forKey: setting.key, stored: persisted[setting.key])
  }

  /// What is known about a secret WITHOUT materializing it: what the settings screen draws a
  /// row from until the user asks to reveal it. Stored, not stored, and a Keychain that will
  /// not answer are told apart without the access panel a legacy-keychain read can raise.
  ///
  /// An override still wins, and still without a Keychain call.
  package func presence(ofSecretKey key: String) -> SecretPresence {
    if let override = resolver.override(forKey: key) { return .stored(override.source) }
    do {
      return try secrets.contains(key) ? .stored(.persistedStore) : .absent
    } catch {
      // NOT `.absent`. A Keychain that refuses is not a Keychain with nothing in it, and
      // collapsing the two is what invites a user to reset a password that was never lost.
      report(keychainFailure: error, key: key)
      return .unreadable
    }
  }

  // MARK: - Dynamic keys
  //
  // Settings declared at RUNTIME rather than compiled in: a service's or plugin's own
  // fields, which arrive from its manifest. They cannot go through `Setting<Value>` because
  // that is a compile-time descriptor and a plugin's fields are data, so these take the key
  // directly.
  //
  // Deliberately NOT a general-purpose escape hatch, and two things hold that: these are
  // `package`, so nothing outside this repository can reach them, and they REFUSE a key a
  // `Setting` declares. A declared key written here would skip its validator and its type tag;
  // read here, it would come back as a string whatever type it was declared as. A declared
  // setting goes through `get` and `set`, and these are for the keys a manifest declares
  // (a service's fields and its prepared stamp), whose caller is a `SettingsScope` or the
  // composition root acting for one.

  /// A dynamically-keyed value, or nil when it has never been set.
  ///
  /// Command line and config file still win, so a plugin's field can be overridden the same
  /// way a core setting can, which matters for support ("run it once with X set") and for
  /// tests.
  package func string(forKey key: String) -> String? {
    assert(
      !Settings.declaredKeys.contains(key),
      "\(key) is a declared setting; read it through `get`, not the string-keyed door")
    return resolver.string(
      forKey: key, stored: persisted[key], readSecret: { readSecret(key) })
  }

  /// Writes a dynamically-keyed value that is not a secret.
  package func set(
    _ value: String, forKey key: String, as writer: SettingsWriter? = nil
  ) async throws {
    try await set(value, forKey: key, isSecret: false, as: writer)
  }

  /// Writes a dynamically-keyed value.
  ///
  /// `isSecret` decides the Keychain rather than a declaration, because for a plugin field
  /// the manifest is the only place that fact exists. `writer` is the service writing its
  /// own field; see `SettingsChange.writers`.
  package func set(
    _ value: String, forKey key: String, isSecret: Bool, as writer: SettingsWriter? = nil
  ) async throws {
    try await write(as: writer) { batch in
      batch.setDynamic(value, forKey: key, isSecret: isSecret)
    }
  }

  /// Removes a dynamically-keyed value entirely.
  ///
  /// A real delete, not a write of `""`: an empty row means "configured, to nothing", and
  /// declared defaults decline to fill it. Reset has to leave the service looking untouched.
  ///
  /// Through the same write lane as `write`, because the row delete and the Keychain delete
  /// are separated by an await: a secret write landing in that window would be deleted after
  /// the fact, leaving a marker row that says a secret is stored and a Keychain with none.
  package func remove(forKey key: String) async throws {
    guard !Settings.declaredKeys.contains(key) else { throw SettingsError.declaredKey(key: key) }
    try await writeLane.run { try await removeInLane(key) }
  }

  /// `remove`, holding the write lane.
  private func removeInLane(_ key: String) async throws {
    // Keychain first, then database, matching `SecretSettings.commit`: a Keychain failure
    // leaves the database untouched so the delete can be retried, and a database failure
    // rolls the Keychain item back instead of leaving an orphaned marker row.
    try await secrets.remove(key) {
      try await repository.delete(key: key)
    }
    persisted.removeValue(forKey: key)
    broadcast(SettingsChange(changedKeys: [key]))
    auditObserver?.settingsDidChange(SettingsWriteRecord(changes: [], removedKeys: [key]))
  }

  // MARK: - Writing

  /// Writes one setting. Prefer `write { }` for anything touching more than one key, or for
  /// a caller that needs to know whether the value moved: `write` returns the change.
  package func set<Value: SettingValue>(
    _ setting: Setting<Value>, to value: Value, as writer: SettingsWriter? = nil
  ) async throws {
    try await write(as: writer) { batch in
      try batch.set(setting, to: value)
    }
  }

  /// A write whose caller cannot propagate the failure (a closure handed to a service, a
  /// SwiftUI action) but must not lose it either. Logged at error level with the key, and
  /// the result says whether the value stuck so the caller can tell the user.
  ///
  /// This is the ONLY sanctioned home for a swallowed settings error. A `try?` on `set`
  /// hides a Keychain refusal or a full disk behind a control that appears to have worked.
  @discardableResult
  package func trySet<Value: SettingValue>(_ setting: Setting<Value>, to value: Value) async
    -> Bool
  {
    do {
      try await set(setting, to: value)
      return true
    } catch {
      logger.error(
        "A setting could not be saved",
        metadata: ["key": .string(setting.key), "error": .string(String(describing: error))])
      return false
    }
  }

  /// Applies a batch and emits exactly one change, naming only the keys whose value moved.
  ///
  /// One change per batch is what stops a UI Save touching five keys from producing five
  /// restart cascades. Only the keys that MOVED is what stops a rewrite of an unchanged value
  /// from becoming a restart loop; see `Commit.changedKeys`. A batch that moved nothing
  /// announces nothing.
  ///
  /// - Parameter writer: the service making the write, when a service is making it through its
  ///   own scope. Carried on the change for every key it moved, so the registry can leave that
  ///   service out when it routes the change; see `SettingsChange.writers`.
  @discardableResult
  package func write(
    as writer: SettingsWriter? = nil, _ body: (inout SettingsBatch) throws -> Void
  ) async throws -> SettingsChange {
    var batch = SettingsBatch()
    try body(&batch)
    guard !batch.operations.isEmpty else { return SettingsChange(changedKeys: []) }

    // Every operation is validated before ANY of them is applied; see `SettingsBatch`.
    try batch.validateAll()

    // SERIALIZED across the whole write, because staging and committing are separated by
    // an await and the actor releases between them. Staging records each secret's PREVIOUS
    // value for rollback, so a second write to the same key in that window would record the
    // first write's value, and a failed first transaction would clobber the second write's
    // committed credential. Settings writes are rare and small; a caller canceled while
    // queued leaves without writing.
    return try await writeLane.run {
      let committed = try await commit(batch)
      let change = SettingsChange(changedKeys: committed.changedKeys, writtenBy: writer)
      guard !change.changedKeys.isEmpty else { return change }
      announce(change, of: committed)
      return change
    }
  }

  /// Applies a batch together with out-of-band secret writes inside `writeLane`, using
  /// `SecretSettings.commit` so partial Keychain failures and database failures both roll
  /// back cleanly without swallowing Keychain read errors.
  func write(
    stagingExternalSecrets externalSecrets: [SecretSettings.Write],
    in secretStore: any SecretStore,
    _ body: (inout SettingsBatch) throws -> Void
  ) async throws {
    var batch = SettingsBatch()
    try body(&batch)
    try batch.validateAll()
    guard !batch.operations.isEmpty || !externalSecrets.isEmpty else { return }

    try await writeLane.run {
      var committed: Commit?
      let external = SecretSettings(store: secretStore)
      _ = try await external.commit(externalSecrets) {
        guard !batch.operations.isEmpty else { return }
        committed = try await self.commit(batch)
      }
      if let committed, !committed.changedKeys.isEmpty {
        announce(SettingsChange(changedKeys: committed.changedKeys), of: committed)
      }
    }
  }

  /// What a committed batch did: the rows it wrote, what they replaced, and which secrets
  /// moved. Enough to say what changed without touching the Keychain again.
  private struct Commit {
    let rows: [StoredRow]
    /// `persisted` as it was BEFORE the rows were applied.
    let previous: [String: StoredValue]
    /// Secrets whose new value differs from the one the Keychain held, as
    /// `SecretSettings.commit` reported.
    let secretsThatMoved: Set<String>

    /// ONLY the keys whose value is not what it was.
    ///
    /// A write that stores the value already there is not a change, and announcing it as one
    /// is how a publish becomes a loop: every connection method republishes `server_address`
    /// on each connect, and each announcement restarts services that then reconnect. The
    /// primary guard against that is a service not restarting on a key it consumes live (see
    /// `HTTPService.liveKeys`); this is the second, and it is the one that holds when the
    /// published value is unchanged.
    ///
    /// A secret is compared too, against the value the Keychain held, because its own row
    /// carries no value to compare: otherwise a service rewriting its own unchanged secret
    /// restarts itself in a loop against its provider's API.
    var changedKeys: Set<String> {
      Set(
        rows.filter { row in
          row.value.isSecret
            ? secretsThatMoved.contains(row.key) : previous[row.key] != row.value
        }.map(\.key))
    }

    /// The audit record for `change`: the same keys the broadcast names, and never a secret's
    /// values, only that the key changed.
    func auditRecord(for change: SettingsChange) -> SettingsWriteRecord {
      SettingsWriteRecord(
        changes: rows.filter { change.changedKeys.contains($0.key) }.map { row in
          SettingsWriteRecord.Change(
            key: row.key,
            isSecret: row.value.isSecret,
            previousJSON: row.value.isSecret ? nil : previous[row.key]?.json,
            currentJSON: row.value.isSecret ? nil : row.value.json
          )
        },
        removedKeys: []
      )
    }
  }

  /// Makes a batch durable: the Keychain and one transaction through `SecretSettings.commit`,
  /// which undoes the Keychain half if the transaction fails, then the in-memory view.
  ///
  /// The in-memory view moves last, so a failed transaction cannot leave `resolve` reporting
  /// a value that is not stored.
  private func commit(_ batch: SettingsBatch) async throws -> Commit {
    let rows = batch.operations.map(\.row)
    let repository = repository
    let secretsThatMoved = try await secrets.commit(batch.operations.compactMap(\.secretWrite)) {
      try await repository.upsert(rows, at: Date())
    }

    let previous = persisted
    for row in rows {
      persisted[row.key] = row.value
    }
    return Commit(rows: rows, previous: previous, secretsThatMoved: secretsThatMoved)
  }

  // MARK: - Observation

  /// Every change from now on. A follower that reads late gets one change naming every key
  /// that moved since it last read; see `changeFollowers`.
  package func changes() -> AsyncStream<SettingsChange> {
    changeFollowers.stream()
  }

  /// Tells every follower and the audit log what moved.
  ///
  /// The audit log is told SYNCHRONOUSLY, here, so the record carries the task-local actor
  /// of whoever called `write`: a request, a service, or the person at the window. An
  /// observer told from the change stream would have lost that by the time it arrived.
  private func announce(_ change: SettingsChange, of commit: Commit) {
    broadcast(change)
    auditObserver?.settingsDidChange(commit.auditRecord(for: change))
  }

  private func broadcast(_ change: SettingsChange) {
    changeFollowers.send(change)
  }

  // MARK: - Failures, said once

  /// Reads a secret, keeping the bookkeeping every read shares.
  private func readSecret(_ key: String) -> SecretRead {
    do {
      let value = try secrets.read(key)
      // A read that works re-arms the alert, so a Keychain that fails, is fixed, and
      // fails again is reported the second time too.
      unreadableSecrets.remove(key)
      guard let value else { return .absent }
      return .value(value)
    } catch {
      report(keychainFailure: error, key: key)
      return .unreadable
    }
  }

  /// Records a Keychain failure once per key per episode, and says so out loud.
  ///
  /// Shared by `readSecret` and `presence(ofSecretKey:)` so the two agree about what
  /// `unreadableSecretKeys` contains: a screen that asked "is anything stored?", got a
  /// refusal, and left the key off that set would go on to present an unreadable secret as
  /// an unset one, which is the whole failure this bookkeeping exists to prevent.
  private func report(keychainFailure error: any Error, key: String) {
    let failure =
      (error as? SettingsError)
      // -1 only if a store other than the Keychain one throws something
      // unexpected; `Security` is not imported here, and BBSettings builds on Linux.
      ?? SettingsError.keychainUnavailable(key: key, status: -1)
    // Raise once per key per episode. `resolve` runs on the authentication path, so
    // without this latch a locked Keychain would spawn a Task per request; the alert
    // center would coalesce them by code, but only after the work had been done.
    if unreadableSecrets.insert(key).inserted {
      if let alerts {
        Task { await alerts.raise(failure, actions: []) }
      } else {
        pendingAlerts.append(failure)
      }
    }
    logger.error(
      "Keychain read failed",
      metadata: [
        "key": .string(key),
        "error": .string(String(describing: failure)),
      ])
  }

  /// Logs what the resolver saw on the way to a value. A refused override is said once per
  /// layer and key, at warning, naming the key and never the value, which may be a
  /// credential; a stored row passed over is said on every read.
  private func log(_ observation: SettingsResolver.Observation, for key: String, as typeTag: String)
  {
    switch observation {
    case .refusedOverride(let layer, let reason):
      guard reportedOverrides.insert("\(layer)|\(key)").inserted else { return }
      logger.warning(
        "Ignoring a setting override the setting refuses",
        metadata: [
          "key": .string(key), "layer": .string("\(layer)"),
          "reason": .string(reason),
        ])
    case .storedTypeMismatch(let found):
      logger.warning(
        "Stored type mismatch; using default",
        metadata: [
          "key": .string(key),
          "expected": .string(typeTag),
          "found": .string(found),
        ])
    case .storedUndecodable(let error):
      logger.warning(
        "Stored value unreadable; using default",
        metadata: [
          "key": .string(key),
          "type": .string(typeTag),
          "error": .string(error),
        ])
    }
  }
}
