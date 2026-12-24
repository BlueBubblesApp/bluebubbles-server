//  MigrationCommands
//  `migrate` and `remove-legacy-credentials`: adopting an Electron installation from a shell.
//
//  Two subcommands rather than one with a flag, because the second is the only irreversible
//  step and the CLI's equivalent of consent is a command the person has to type by name. The
//  app has a wizard to ask in; `migrate` never runs a step that takes something away from
//  the old installation (`MigrationStep.requiresExplicitConsent`).

import ArgumentParser
import BlueBubblesServerCore
import Foundation

extension BlueBubblesServerCommand {

  struct Migrate: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Adopt an existing Electron installation, then exit. Required before a first start."
    )

    @OptionGroup var storage: StorageOptions

    func run() async throws {
      let storage = try await BlueBubblesServerCommand.lockedStorage(self.storage)
      try await BlueBubblesServerCommand.audited(storage) {
        try await Self.migrate(storage: storage)
      }
    }

    /// Runs the outstanding steps that need no consent and reports what happened.
    ///
    /// Not every actionable step, and that distinction is load-bearing: `isActionable` would
    /// sweep in the optional steps too, and a second `migrate` would then delete the
    /// plaintext credentials (the one irreversible thing here) with nobody asked.
    ///
    /// Prints per step rather than a single line: a run that moved settings and failed on
    /// credentials has to say so, because the two are retried independently and the user
    /// needs to know which one to look at.
    static func migrate(storage: ServerComposition.Storage) async throws {
      let status = await MigrationStateStore.status(in: storage.settings)
      // Everything actionable that does not take something away from the old installation;
      // see `MigrationStep.requiresExplicitConsent`. Not whether a step blocks start, which
      // would exclude the right two steps by accident and the record import with them.
      let outstanding = status.steps.filter {
        $0.isActionable && !$0.step.requiresExplicitConsent
      }

      guard !outstanding.isEmpty else {
        print("Nothing to migrate: no Electron installation was found that has not been adopted.")
        Self.reportOptional(status)
        return
      }

      var failed = false
      for entry in outstanding {
        let report = await storage.runMigration(entry.step)
        let mark = report.state == .completed ? "OK  " : "FAIL"
        print("\(mark) \(report.step.rawValue): \(report.detail)")
        if report.state != .completed { failed = true }
      }

      if failed {
        // Non-zero, so a script or a launchd job can tell. The completed steps stay
        // recorded, so a re-run picks up only what is left.
        throw ExitCode.failure
      }
      print("Migration complete.")
      Self.reportOptional(await MigrationStateStore.status(in: storage.settings))
    }

    /// Names what is left that this command deliberately did NOT do.
    ///
    /// Optional steps are never run here. Saying so (with the command that would run them)
    /// is what keeps "it did not happen" from reading as "it is not offered".
    static func reportOptional(_ status: MigrationStatus) {
      let optional = status.steps.filter { $0.isActionable && $0.step.requiresExplicitConsent }
      guard !optional.isEmpty else { return }
      print("")
      // Certificates first, because it is the one that needs no action. Named anyway: a step
      // nobody mentions is a step nobody knows exists.
      for entry in optional where entry.step == .certificates {
        print(
          """
          Your previous installation's TLS certificate is still on disk. Nothing needs doing: \
          this server adopts it into the Keychain the next time it starts. Moving it sooner, \
          which also removes the files and so stops the previous version serving HTTPS, is \
          offered in the app's setup assistant.
          """)
      }
      for entry in optional where entry.step == .plaintextSecrets {
        print(
          """
          Your previous installation still holds your password and tunnel tokens as readable \
          text. They have been copied into the Keychain, so the old copies can be removed:

              bluebubbles-server remove-legacy-credentials

          This cannot be undone, and the previous version would no longer have its credentials.
          """)
      }
    }
  }

  /// The irreversible step, run only when asked for by name.
  struct RemoveLegacyCredentials: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: """
        Delete the credentials an older installation left readable in its config database, \
        then exit. Irreversible, and separate from migrate on purpose.
        """)

    @OptionGroup var storage: StorageOptions

    func run() async throws {
      let storage = try await BlueBubblesServerCommand.lockedStorage(self.storage)
      try await BlueBubblesServerCommand.audited(storage) {
        try await Self.remove(storage: storage)
      }
    }

    static func remove(storage: ServerComposition.Storage) async throws {
      let status = await MigrationStateStore.status(in: storage.settings)
      let entry = status[.plaintextSecrets]

      guard entry.hasArtifact else {
        print("Nothing to remove: no readable credentials were found.")
        return
      }
      guard entry.isUnlocked else {
        // The copy has to exist first. Deleting before it does destroys the only copy.
        print(
          """
          Refusing: the settings have not been adopted yet, so these credentials have not been \
          copied anywhere. Run `bluebubbles-server migrate` first.
          """)
        throw ExitCode.failure
      }

      let report = await storage.runMigration(.plaintextSecrets)
      print("\(report.state == .completed ? "OK  " : "FAIL") \(report.detail)")
      if report.state != .completed { throw ExitCode.failure }
    }
  }
}
