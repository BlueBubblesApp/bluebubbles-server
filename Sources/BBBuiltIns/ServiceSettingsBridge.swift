//  ServiceSettingsBridge
//  Where a manifest's declarations meet the real settings store.
//
//  Two jobs, both of which have to happen before any service reads a setting:
//
//    1. Stamp each manifest as prepared on this install, so the composition root can tell a
//       service this install has never seen from one it has: the difference between
//       switching a default-off service off on an upgrade and switching it off again after
//       the person turned it on.
//    2. Seed declared defaults, so a field with a declared default has the value its
//       manifest says a first install should have.
//
//  Ordered before the registry starts anything: seeding after a service has read its
//  settings means it configured itself without the defaults and will not look again.
//
//  Lives in BBBuiltIns rather than the composition root: the app calls `resetToDefaults` and
//  `missingRequiredFields` for the integrations screens, and it should not have to link the
//  wiring to reach two functions over a manifest and a store.
//
//  See `.claude/docs/architecture.md`.

import BBDiagnostics
import BBServiceKit
import BBSettings
import Foundation
import Logging

package enum ServiceSettingsBridge {

  /// Checks every manifest before anything it describes is allowed to run.
  ///
  /// Third-party manifests MUST be validated: they are the untrusted input the validator
  /// exists for. Core manifests are validated too, and the reason is cost rather than
  /// suspicion: the whole pass is a few hundred string comparisons over two dozen manifests,
  /// far below the noise floor of opening a database, and skipping it would mean the rules
  /// that protect users from plugins are never exercised on the code path that actually
  /// ships. A built-in that violates them is a bug we would rather find at launch than
  /// discover when a plugin author copies it as an example.
  ///
  /// Fatal problems are reported and the service is refused; a category conflict is
  /// reported and honored, because "you have two connection methods selected" is a state a
  /// user can be in and be asked to fix, not a reason to refuse to boot.
  ///
  /// - Returns: The manifests that may be started.
  @discardableResult
  package static func validate(
    manifests: [ServiceManifest],
    enabled: Set<ServiceIdentifier>,
    logger: Logger,
    alerts: AlertCenter?
  ) async -> [ServiceManifest] {
    let problems = ManifestValidator.validate(
      all: manifests,
      secretKeys: Settings.secretKeys,
      enabled: enabled
    )
    guard !problems.isEmpty else { return manifests }

    var refused: Set<ServiceIdentifier> = []
    for problem in problems {
      if problem.isFatal {
        logger.error(
          "A service manifest is invalid",
          metadata: [
            "problem": .string(String(describing: problem))
          ])
        refused.formUnion(Self.services(in: problem))
      } else {
        logger.warning(
          "A service configuration needs attention",
          metadata: [
            "problem": .string(String(describing: problem))
          ])
        await alerts?.raise(
          UserAlert(
            severity: .warning,
            title: "Two connection methods are enabled",
            body: problem.description,
            source: .integrations,
            actions: [.openSettings(.settings)],
            dedupeKey: .manifestExclusiveConflict
          )
        )
      }
    }

    guard !refused.isEmpty else { return manifests }
    return manifests.filter { !refused.contains($0.id) }
  }

  /// Which services a problem implicates, so only those are refused.
  private static func services(in problem: ManifestProblem) -> [ServiceIdentifier] {
    switch problem {
    case .malformedIdentifier(let id), .duplicateIdentifier(let id), .dependsOnItself(let id),
      .fieldsWithoutFieldSet(let id):
      [id]
    // Both: neither may start while one owns the other's settings.
    case .nestedIdentifier(let inner, let outer):
      [inner, outer]
    case .unknownDependency(let service, _),
      .duplicatePermission(let service, _),
      .permissionWithoutPurpose(let service, _),
      .entitlementRequestsSecret(let service, _),
      .entitlementReservedForBuiltIns(let service, _),
      .duplicateFieldKey(let service, _),
      .conditionReferencesUnknownField(let service, _),
      .emptySelect(let service, _),
      .fieldWithoutHandle(let service, _),
      .handleWithoutField(let service, _),
      .handleDoesNotReadKind(let service, _),
      .hostTooOld(let service, _, _),
      .malformedToolIdentifier(let service, _),
      .duplicateTool(let service, _),
      .toolWithoutBuilds(let service, _),
      .duplicateToolBuild(let service, _, _),
      .toolWithoutSpawnProcess(let service, _),
      .toolHostNotDeclared(let service, _, _),
      .unverifiableTool(let service, _),
      .recommendedVersionNotAddressable(let service, _),
      .incoherentVersionRange(let service, _),
      .recommendedVersionOutsideCompatibleRange(let service, _):
      [service]
    // Every service in the cycle is unstartable, not just the one named first.
    case .dependencyCycle(let path):
      path
    case .exclusiveCategoryConflict:
      []
    }
  }

  /// The key a service's prepared stamp is stored under, inside its own namespace.
  ///
  /// Double-underscored so it cannot collide with a declared field. Its absence is what
  /// `ServerComposition.seedDisabledServices` reads as "this install has never seen the
  /// service"; its value is the manifest version last prepared, which nothing reads.
  package static func preparedStampKey(for manifest: ServiceManifest) -> String {
    "\(manifest.id.settingsNamespace)__version"
  }

  /// Stamps and seeds every manifest's settings.
  package static func prepare(
    manifests: [ServiceManifest],
    store: SettingsStore,
    logger: Logger
  ) async {
    for manifest in manifests {
      do {
        let key = preparedStampKey(for: manifest)
        if await store.string(forKey: key) != manifest.version {
          try await store.set(manifest.version, forKey: key, isSecret: false)
        }
      } catch {
        // The service still starts. An unwritten stamp only means the next start treats
        // the service as new to this install again, which matters to a default-off service
        // alone, and someone should know why it was switched off a second time.
        logger.error(
          "A service could not be recorded as prepared on this install",
          metadata: [
            "service": .string(manifest.id.rawValue),
            "error": .string(String(describing: error)),
          ])
      }

      do {
        try await seedDefaults(manifest, store: store)
      } catch {
        logger.error(
          "A service's default settings could not be written",
          metadata: [
            "service": .string(manifest.id.rawValue),
            "error": .string(String(describing: error)),
          ])
      }
    }
  }

  /// Writes a declared default for any field that has never been set.
  ///
  /// Only where a default is meaningful: a `select`'s first option, and a `toggle` declared
  /// on. A text field's "default" is the empty string, and writing that would turn "never
  /// configured" into "configured as empty", which the required-field check below would
  /// then fail to catch.
  ///
  /// An off-by-default toggle is not seeded either, because an unset flag already reads as
  /// `false`: writing it would only turn "never chosen" into "chosen", and a later change
  /// to that default would then be ignored on every existing install.
  package static func seedDefaults(_ manifest: ServiceManifest, store: SettingsStore) async throws {
    for field in manifest.fields {
      let value: String
      switch field.kind {
      case .select(let options):
        guard let first = options.first else { continue }
        value = first.value
      case .toggle(let isOnByDefault):
        guard isOnByDefault else { continue }
        value = "true"
      default:
        continue
      }
      let key = manifest.storageKey(for: field.key)
      // Only when never set. Someone who has explicitly turned an on-by-default toggle
      // off has chosen that, and a seed must not undo it on the next launch.
      guard await store.string(forKey: key) == nil else { continue }
      try await store.set(value, forKey: key, isSecret: field.isSecret)
    }
  }

  /// Clears everything a service has stored and puts its declared defaults back.
  ///
  /// Scoped to the service's own namespace, so "reset zrok" cannot touch ngrok's
  /// configuration or the core settings: the same prefix rule that governs reads. Which is
  /// also why this is safe to offer per service at all: without namespaces, "reset" would
  /// have to mean "reset everything".
  ///
  /// The prepared stamp (`preparedStampKey(for:)`) is DELIBERATELY kept. It is bookkeeping,
  /// not configuration: clearing it would make the next launch treat the service as new to
  /// this install, and a default-off service the person had switched on would be switched
  /// off again.
  ///
  /// - Returns: How many stored values were cleared, so the caller can say "nothing to
  ///   reset" rather than claiming to have done something.
  @discardableResult
  package static func resetToDefaults(
    _ manifest: ServiceManifest,
    store: SettingsStore
  ) async throws -> Int {
    var cleared = 0
    for field in manifest.fields {
      let key = manifest.storageKey(for: field.key)
      guard let existing = await store.string(forKey: key), !existing.isEmpty else { continue }
      // Removed, not blanked. A row holding "" is still a row, and `seedDefaults`
      // below would then decline to fill it because something is already there, so a
      // reset would clear the value and fail to restore the default in one go.
      try await store.remove(forKey: key)
      cleared += 1
    }

    // Put back the values the manifest says a fresh install should have.
    try await seedDefaults(manifest, store: store)
    return cleared
  }

  /// Required fields a service has no value for.
  ///
  /// Reported rather than enforced here: whether a missing field should stop the service is
  /// the service's decision, and it is the one that can explain what the field is for.
  ///
  /// `visibleWhen` is honored, and it has to be: a field the form is not SHOWING cannot be
  /// one the user has failed to fill in. Without this, the first conditional-and-required
  /// field anyone declares turns into a permanent complaint on the connection row ("needs:
  /// Tunnel Token" for every user who picked the mode that has no token) pointing at a
  /// control that is not on screen. The rule matches `ServiceFormView.isVisible`, which is
  /// what decides whether the user was ever asked.
  package static func missingRequiredFields(
    _ manifest: ServiceManifest,
    store: SettingsStore
  ) async -> [FieldDescriptor] {
    var missing: [FieldDescriptor] = []
    for field in manifest.fields where field.isRequired {
      if let condition = field.visibleWhen {
        let sibling = await store.string(
          forKey: manifest.storageKey(for: condition.field)
        )
        guard condition.isSatisfied(by: sibling ?? "") else { continue }
      }
      let value = await store.string(forKey: manifest.storageKey(for: field.key))
      if value?.isEmpty ?? true { missing.append(field) }
    }
    return missing
  }
}
