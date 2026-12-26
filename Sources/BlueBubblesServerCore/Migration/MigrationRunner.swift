//  MigrationRunner
//  Runs one migration step and records what happened.
//
//  Every step is safe to retry after a failure, and none is run without being asked for.
//  Those two properties are the whole point of the type: a migration that runs itself has no
//  record of a partial run and no way for anyone to say no.
//
//  Why retry is safe. The Electron `config.db` is opened READ-ONLY and never written, so the
//  source cannot drift under us: re-running writes the same bytes from the same rows. What
//  is NOT safe is re-running after SUCCESS, because the import writes every key it finds
//  with no comparison to the current value and would revert whatever the user changed since.
//  That is what the recorded state prevents, and why the state is written in the same
//  transaction as the import rather than after it.

import BBCertificates
import BBCore
import BBPersistence
import BBPushKit
import BBSettings
import BBSystem
import Foundation
import Logging

package enum MigrationRunner {

  package struct StepReport: Sendable, Equatable {
    package let step: MigrationStep
    package let state: MigrationStepState
    /// One line, fit to print or to put under a wizard step.
    package let detail: String

    package init(step: MigrationStep, state: MigrationStepState, detail: String) {
      self.step = step
      self.state = state
      self.detail = detail
    }
  }

  /// Runs one step, whatever its recorded state.
  ///
  /// The caller decides whether it should run; this records the outcome either way, so a
  /// failure is remembered as `.failed` with its reason rather than looking like it was
  /// never attempted.
  @discardableResult
  package static func run(
    _ step: MigrationStep,
    settings: SettingsStore,
    secrets: any SecretStore,
    database: AppDatabase,
    logger: Logger,
    base: URL = ApplicationSupport.directory
  ) async -> StepReport {
    do {
      let outcome = try await perform(
        step, settings: settings, secrets: secrets, database: database, logger: logger,
        base: base)
      // Only when the step did not already record itself inside its own transaction. The
      // settings import writes the marker in the SAME batch as the values, which is what
      // closes the window where the import has landed and nothing says so.
      if !outcome.recordedItself {
        await MigrationStateStore.record(.completed, for: step, in: settings)
      }
      return StepReport(step: step, state: .completed, detail: outcome.detail)
    } catch let error as MigrationError {
      // A prerequisite violation is a REFUSAL TO ACT, not an attempt that failed. Recording
      // it as `.failed` would leave a step that was never legitimately started looking like
      // it had been tried and broken, and the UI offers "Try Again" for a failed step,
      // which would be the wrong invitation. State stays as it was.
      if case .prerequisiteNotMet = error {
        let reason = DiagnosticText.sentence(for: error)
        logger.error(
          "Migration step refused",
          metadata: ["step": .string(step.rawValue), "error": .string(reason)]
        )
        return StepReport(step: step, state: .pending, detail: reason)
      }
      let reason = DiagnosticText.sentence(for: error)
      await MigrationStateStore.record(.failed, for: step, in: settings)
      logger.error(
        "Migration step failed",
        metadata: ["step": .string(step.rawValue), "error": .string(reason)]
      )
      return StepReport(step: step, state: .failed, detail: reason)
    } catch {
      let reason = DiagnosticText.sentence(for: error)
      await MigrationStateStore.record(.failed, for: step, in: settings)
      logger.error(
        "Migration step failed",
        metadata: ["step": .string(step.rawValue), "error": .string(reason)]
      )
      return StepReport(step: step, state: .failed, detail: reason)
    }
  }

  /// Records that the user said no. Never offered again, and never blocks a start.
  package static func decline(_ step: MigrationStep, settings: SettingsStore) async {
    await MigrationStateStore.record(.declined, for: step, in: settings)
  }

  /// What a step did, and whether it already wrote its own marker.
  private struct Outcome {
    let detail: String
    /// True when the step recorded `.completed` inside its own transaction, so the caller
    /// must not write it a second time.
    var recordedItself = false
  }

  private static func perform(
    _ step: MigrationStep, settings: SettingsStore, secrets: any SecretStore,
    database: AppDatabase, logger: Logger, base: URL
  ) async throws -> Outcome {
    switch step {
    case .settings: try await importSettings(settings: settings, secrets: secrets, base: base)
    case .pushCredentials: try await movePushCredentials(secrets: secrets, base: base)
    case .plaintextSecrets: try await removePlaintextSecrets(settings: settings, base: base)
    case .savedRecords: try await importSavedRecords(database: database, logger: logger, base: base)
    case .certificates: try await moveCertificates(settings: settings, secrets: secrets, base: base)
    }
  }

  /// The Electron configuration, imported in one transaction with the markers that say so.
  private static func importSettings(settings: SettingsStore, secrets: any SecretStore, base: URL)
    async throws -> Outcome
  {
    let migration = LegacyConfigMigration()
    let database = base.appendingPathComponent("config.db")
    // A database that is there and cannot be read is not "nothing to read": `run` throws
    // for it, so the step is recorded `.failed` with the reason and keeps blocking,
    // rather than completed with nothing imported and never offered again.
    let hasDatabase = migration.source(at: database) == .present

    // Both markers, in the import's own transaction. `legacy_config_imported` is kept so
    // a downgrade to a build that only knows that key still sees the import as done.
    let markers: @Sendable (inout SettingsBatch) throws -> Void = { batch in
      try batch.set(Settings.legacyConfigImported, to: true)
      try batch.set(
        MigrationStep.settings.setting, to: MigrationStepState.completed.rawValue)
    }
    let recording: (@Sendable (inout SettingsBatch) throws -> Void)? =
      hasDatabase ? markers : nil

    let result = try await migration.run(
      from: database, into: settings, secrets: secrets, recording: recording
    )

    // No legacy database means nothing was written and there is no transaction to join,
    // so the caller records it instead.
    guard hasDatabase else {
      return Outcome(detail: "no Electron configuration to read")
    }
    // A key that did not land is named here, which is the one place a person reads about
    // this step. The step still completes: the rest is committed, and re-running would
    // revert whatever the user has changed since.
    var detail =
      "\(result.imported.count) settings, \(result.secretsMoved.count) secrets moved to the Keychain"
    if !result.notCarriedOver.isEmpty {
      detail +=
        ". Not carried over: "
        + result.notCarriedOver.map { "\($0.key): \($0.reason)" }.joined(separator: "; ")
    }
    return Outcome(detail: detail, recordedItself: true)
  }

  /// The Firebase credential files, moved into the Keychain.
  private static func movePushCredentials(secrets: any SecretStore, base: URL) async throws
    -> Outcome
  {
    let store = PushCredentialStore(secrets: secrets)
    let moved = try await PushCredentialMigration.migrateIfNeeded(into: store, from: base)
    // Not atomic with anything, and it does not need to be: the Keychain cannot join a
    // database transaction, and each file is guarded on its own so a retry finishes what
    // an interrupted run left.
    return Outcome(
      detail: moved ? "Firebase credentials moved into the Keychain" : "nothing to move")
  }

  /// The plaintext credentials the settings import left in `config.db`, removed.
  private static func removePlaintextSecrets(settings: SettingsStore, base: URL) async throws
    -> Outcome
  {
    // Guarded twice on purpose. `MigrationStep.prerequisite` stops the wizard OFFERING
    // this before the settings import has completed; this re-checks at the moment of
    // deletion, because the call is public and the consequence of getting it wrong is a
    // password that exists nowhere.
    guard await MigrationStateStore.state(of: .settings, in: settings) == .completed else {
      throw MigrationError.prerequisiteNotMet(step: .plaintextSecrets, needs: .settings)
    }
    let removed = try LegacyConfigMigration().removePlaintextSecrets(
      at: base.appendingPathComponent("config.db"))
    return Outcome(
      detail: removed.isEmpty
        ? "no readable credentials were left"
        : "removed \(removed.count.counted("plaintext credential"))")
  }

  /// The devices, webhooks and scheduled messages the Electron server kept.
  private static func importSavedRecords(database: AppDatabase, logger: Logger, base: URL)
    async throws -> Outcome
  {
    let migration = LegacyRecordMigration()
    let result = try await migration.run(
      from: base.appendingPathComponent("config.db"), into: database, logger: logger)
    guard !result.isEmpty else {
      return Outcome(detail: "nothing to import")
    }
    // Both counts, because they answer different questions: what came across, and what
    // was already here and deliberately left alone by a second run.
    var parts = ["\(result.devicesImported) devices"]
    parts.append("\(result.webhooksImported) webhooks")
    parts.append("\(result.scheduledImported) scheduled messages")
    if result.scheduledLapsed > 0 {
      // Named out loud. These are messages the person expected to be sent and which now
      // never will be; a count that hid inside "imported" would be a silent loss wearing
      // a success message.
      parts.append("\(result.scheduledLapsed) already overdue and recorded as not sent")
    }
    return Outcome(detail: parts.joined(separator: ", "))
  }

  /// The TLS certificate on disk, moved into the Keychain.
  private static func moveCertificates(settings: SettingsStore, secrets: any SecretStore, base: URL)
    async throws -> Outcome
  {
    // Move into the Keychain: copy, verify, record where it came from, then delete.
    //
    // Deleting is safe only because `install` verifies by reading back and throws otherwise,
    // so nothing is removed until something else definitely holds it. A failure here leaves
    // the files exactly where they are and the step retryable.
    let disk = CertificateStore(directory: base.appendingPathComponent("Certs"))
    guard disk.exists else { return Outcome(detail: "no certificate on disk") }

    let material = try disk.load()
    let keychain = CertificateKeychainStore(secrets: secrets)
    // Throws if the read-back does not match, so a partial write cannot be recorded as a
    // success and then leave the next start with half a pair.
    try await keychain.install(material)

    // Provenance, which `expiration.txt`'s presence encodes on an Electron install. Recorded
    // AFTER the material is safely stored: a certificate marked self-signed that is not
    // actually in the Keychain would be a certificate the renewer feels free to replace.
    //
    // `CertificateProvenance` decides, as it does for the start's own adoption.
    let marker = disk.recordedExpiration()
    let origin: TLSCertificateOrigin
    if let record = CertificateProvenance.toRecord(
      marker: marker, recordedOrigin: await settings.get(Settings.tlsCertificateOrigin))
    {
      origin = record.origin
      try await settings.write { batch in
        try batch.set(Settings.tlsCertificateOrigin, to: record.origin.rawValue)
        try batch.set(Settings.tlsCertificateExpiresAt, to: record.expiresAt)
      }
    } else {
      origin = marker == nil ? .imported : .selfSigned
    }
    // After the provenance rows, not before: a certificate whose origin was never recorded
    // is one the renewer will not touch, which is survivable, but deleting the files first
    // would leave a failure here with nothing on disk to re-read.
    disk.clear()

    return Outcome(
      detail: origin == .imported
        ? "your own certificate is now in the Keychain"
        : "the generated certificate is now in the Keychain")
  }
}

package enum MigrationError: Error, Equatable {
  case prerequisiteNotMet(step: MigrationStep, needs: MigrationStep)
}

extension MigrationError: BBError {
  package var code: String {
    switch self {
    case .prerequisiteNotMet: "migration.prerequisite_not_met"
    }
  }
  package var domain: Subsystem { .migration }
  package var title: String { "Migration step unavailable" }
  package var body: String {
    switch self {
    case .prerequisiteNotMet(let step, let needs):
      """
      The \(step.rawValue) step cannot run until \(needs.rawValue) has completed. \
      Removing the old credentials before they have been copied would delete the only copy.
      """
    }
  }
}
