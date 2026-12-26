//  ManifestValidation
//  Checking a manifest before anything it describes is allowed to run.
//
//  Every check here exists because the alternative is a failure that happens later and reads
//  as something else. A duplicate identifier silently steals another service's settings; a
//  cycle deadlocks startup; an entitlement naming a secret key is a credential leak that
//  looks like ordinary configuration. All of them are cheap to catch at load and expensive to
//  diagnose at runtime.
//
//  Validation is one function over data, deliberately: every manifest it sees is a built-in
//  compiled into the binary (nothing loads another), and checking data rather than code is
//  what lets the same function hold the whole set at start-up. The checks that name a
//  manifest that is not built in (`isBuiltIn`) are the plugin boundary, kept on purpose for
//  the loader that is planned; see `ServiceManifest.swift`.
//
//  See `docs/agents/architecture.md` and `docs/EVENTS.md`.

import BBCore
import Foundation

package enum ManifestProblem: Sendable, Equatable, CustomStringConvertible {
  case malformedIdentifier(ServiceIdentifier)
  case duplicateIdentifier(ServiceIdentifier)
  /// One identifier's namespace contains another's, so the outer service owns the inner
  /// one's settings, secrets included.
  case nestedIdentifier(ServiceIdentifier, inside: ServiceIdentifier)
  case unknownDependency(service: ServiceIdentifier, missing: ServiceIdentifier)
  case dependencyCycle([ServiceIdentifier])
  case dependsOnItself(ServiceIdentifier)
  case entitlementRequestsSecret(service: ServiceIdentifier, key: String)
  /// A third-party plugin asked for something only built-in services may have.
  case entitlementReservedForBuiltIns(service: ServiceIdentifier, entitlement: Entitlement)
  case duplicateFieldKey(service: ServiceIdentifier, key: String)
  case conditionReferencesUnknownField(service: ServiceIdentifier, field: String)
  case emptySelect(service: ServiceIdentifier, field: String)
  /// A built-in with form fields and no field set, so its service could only name them by
  /// string.
  case fieldsWithoutFieldSet(service: ServiceIdentifier)
  /// A form field its field set has no handle for.
  case fieldWithoutHandle(service: ServiceIdentifier, field: String)
  /// A handle in the field set that names no form field: a read of it answers unset.
  case handleWithoutField(service: ServiceIdentifier, field: String)
  /// A handle whose type the field's kind does not store, such as a flag on a text field.
  case handleDoesNotReadKind(service: ServiceIdentifier, field: String)
  case hostTooOld(service: ServiceIdentifier, requires: Int, have: Int)
  /// Two services in a category that permits only one active member.
  case exclusiveCategoryConflict(category: ServiceCategory, services: [ServiceIdentifier])
  case duplicatePermission(service: ServiceIdentifier, permission: PermissionID)
  case permissionWithoutPurpose(service: ServiceIdentifier, permission: PermissionID)
  /// A tool id that would not be safe as a directory name.
  case malformedToolIdentifier(service: ServiceIdentifier, tool: String)
  case duplicateTool(service: ServiceIdentifier, tool: String)
  /// A tool with no build for any architecture: nothing could ever be installed.
  case toolWithoutBuilds(service: ServiceIdentifier, tool: String)
  case duplicateToolBuild(service: ServiceIdentifier, tool: String, architecture: ToolArchitecture)
  case toolWithoutSpawnProcess(service: ServiceIdentifier, tool: String)
  case toolHostNotDeclared(service: ServiceIdentifier, tool: String, host: String)
  /// An unsigned tool with nothing else checking the bytes.
  case unverifiableTool(service: ServiceIdentifier, tool: String)
  /// A recommended version that the vendor offers no way to ask for.
  case recommendedVersionNotAddressable(service: ServiceIdentifier, tool: String)
  /// A compatible range no version could satisfy: a floor at or above the ceiling, or a
  /// range declaring neither bound.
  case incoherentVersionRange(service: ServiceIdentifier, tool: String)
  /// A tool that would download a version it then refuses to use.
  case recommendedVersionOutsideCompatibleRange(service: ServiceIdentifier, tool: String)

  package var description: String {
    switch self {
    case .malformedIdentifier(let id):
      "'\(id)' is not a valid service identifier."
    case .duplicateIdentifier(let id):
      "Two services claim the identifier '\(id)'. Identifiers own a settings namespace, "
        + "so the second would read and overwrite the first's configuration."
    case .nestedIdentifier(let inner, let outer):
      "'\(inner)' sits inside '\(outer)'. A service owns every setting under its own "
        + "identifier, so '\(outer)' would read and overwrite all of '\(inner)''s, its "
        + "credentials included."
    case .unknownDependency(let service, let missing):
      "\(service) depends on '\(missing)', which is not installed."
    case .dependencyCycle(let path):
      "Dependency cycle: \(path.map(\.rawValue).joined(separator: " -> "))."
    case .dependsOnItself(let id):
      "\(id) lists itself as a dependency."
    case .entitlementRequestsSecret(let service, let key):
      "\(service) asks to read '\(key)', which is a secret. Secrets are never handed "
        + "out; request the operation instead (for example authenticateRequests)."
    case .entitlementReservedForBuiltIns(let service, let entitlement):
      "\(service) is not a built-in service and may not request: "
        + entitlement.userFacingDescription
    case .duplicateFieldKey(let service, let key):
      "\(service) declares the field '\(key)' twice."
    case .conditionReferencesUnknownField(let service, let field):
      "\(service) has a field shown only when '\(field)' has a value, but declares no "
        + "field called '\(field)'."
    case .emptySelect(let service, let field):
      "\(service)'s field '\(field)' is a list with no options."
    case .fieldsWithoutFieldSet(let service):
      "\(service) declares form fields but no field set, so its service has no typed "
        + "handle to read them by. Pass `fields:` to the manifest."
    case .fieldWithoutHandle(let service, let field):
      "\(service) declares the field '\(field)', and its field set has no handle for it."
    case .handleWithoutField(let service, let field):
      "\(service)'s field set has a handle for '\(field)', which its form does not declare, "
        + "so reading it would answer unset."
    case .handleDoesNotReadKind(let service, let field):
      "\(service)'s handle for '\(field)' reads a type that kind of field does not store."
    case .hostTooOld(let service, let requires, let have):
      "\(service) needs plugin API version \(requires); this server provides \(have)."
    case .exclusiveCategoryConflict(let category, let services):
      "Only one \(category.displayName) can be active at a time, but these are all "
        + "enabled: \(services.map(\.rawValue).joined(separator: ", "))."
    case .duplicatePermission(let service, let permission):
      "\(service) declares the macOS permission '\(permission)' twice."
    case .permissionWithoutPurpose(let service, let permission):
      "\(service) declares the macOS permission '\(permission)' without saying what it "
        + "needs it for. The reason is the whole of what a user has to judge it by."
    case .malformedToolIdentifier(let service, let tool):
      "\(service) declares a program called '\(tool)', which is not a usable name. "
        + "A tool id becomes a directory name, so it may not contain separators."
    case .duplicateTool(let service, let tool):
      "\(service) declares the program '\(tool)' twice."
    case .toolWithoutBuilds(let service, let tool):
      "\(service) declares the program '\(tool)' with no build for any architecture, "
        + "so it could never be installed."
    case .duplicateToolBuild(let service, let tool, let architecture):
      "\(service)'s program '\(tool)' declares two \(architecture.displayName) builds."
    case .toolWithoutSpawnProcess(let service, let tool):
      "\(service) needs the program '\(tool)' but did not ask to run a program. "
        + "Add the spawnProcess entitlement so the permission is shown to the user."
    case .toolHostNotDeclared(let service, let tool, let host):
      "\(service) downloads '\(tool)' from \(host), which is not in the hosts it "
        + "declared. Every host a service reaches has to be on its permissions list."
    case .unverifiableTool(let service, let tool):
      "\(service)'s program '\(tool)' is neither signed nor published with checksums, "
        + "so nothing would check what was downloaded."
    case .recommendedVersionNotAddressable(let service, let tool):
      "\(service) recommends a version of '\(tool)', but that program is published as a "
        + "single URL that always serves the current build; there is no way to ask "
        + "for a particular version, so the recommendation could never be honored."
    case .incoherentVersionRange(let service, let tool):
      "\(service) declares a range of '\(tool)' versions that nothing could satisfy, so "
        + "every copy already on the Mac would be refused and no reason given."
    case .recommendedVersionOutsideCompatibleRange(let service, let tool):
      "\(service) recommends a version of '\(tool)' that falls outside the versions it "
        + "says it can drive, so it would download a build and then refuse to use the "
        + "same build found on disk."
    }
  }

  /// Whether this stops the service from loading.
  ///
  /// An exclusive-category conflict is the one that does NOT: it is a configuration state a
  /// user can be in and be asked to resolve, not a broken manifest. Refusing to start the
  /// server over it would turn "you picked two connection methods" into "your server will
  /// not boot".
  package var isFatal: Bool {
    if case .exclusiveCategoryConflict = self { return false }
    return true
  }
}

package enum ManifestValidator {

  /// Validates one manifest in isolation.
  ///
  /// - Parameter secretKeys: Keys the host stores as secrets. Passed in rather than read from
  ///   `Settings` so a test can prove the secret rule with a key of its own choosing, and so
  ///   an out-of-process host can answer for its own set rather than this binary's.
  ///
  ///   Not to keep this module free of the settings layer: it depends on `BBSettings`
  ///   already, and treating that as a constraint is how a type lands in the wrong module.
  package static func validate(
    _ manifest: ServiceManifest,
    secretKeys: Set<String>,
    hostVersion: Int = ServiceManifest.hostAPIVersion
  ) -> [ManifestProblem] {
    var problems: [ManifestProblem] = []

    if !manifest.id.isWellFormed {
      problems.append(.malformedIdentifier(manifest.id))
    }
    if manifest.dependencies.contains(manifest.id) {
      problems.append(.dependsOnItself(manifest.id))
    }
    if manifest.minimumHostVersion > hostVersion {
      problems.append(
        .hostTooOld(
          service: manifest.id, requires: manifest.minimumHostVersion, have: hostVersion
        ))
    }

    problems.append(contentsOf: validateEntitlements(manifest, secretKeys: secretKeys))
    problems.append(contentsOf: validatePermissions(manifest))
    problems.append(contentsOf: validateForm(manifest))
    problems.append(contentsOf: validateTools(manifest))
    return problems
  }

  /// Validates a whole set together: the checks that only make sense across services.
  package static func validate(
    all manifests: [ServiceManifest],
    secretKeys: Set<String>,
    enabled: Set<ServiceIdentifier>? = nil,
    hostVersion: Int = ServiceManifest.hostAPIVersion
  ) -> [ManifestProblem] {
    // Every service's secret FIELDS as well as the core secrets. Checked against the core
    // list alone, a manifest could declare `readSettings` on another service's token (the
    // ngrok auth token, a tunnel key) and pass.
    let secrets = ServiceManifest.secrets(core: secretKeys, of: manifests)
    var problems = manifests.flatMap {
      validate($0, secretKeys: secrets, hostVersion: hostVersion)
    }

    var seen: Set<ServiceIdentifier> = []
    for manifest in manifests {
      if !seen.insert(manifest.id).inserted {
        problems.append(.duplicateIdentifier(manifest.id))
      }
    }

    // Ownership is a namespace PREFIX, so an identifier nested in another hands the outer
    // service the inner one's settings without any entitlement saying so.
    for inner in manifests {
      for outer in manifests
      where outer.id != inner.id
        && inner.id.settingsNamespace.hasPrefix(outer.id.settingsNamespace)
      {
        problems.append(.nestedIdentifier(inner.id, inside: outer.id))
      }
    }

    let known = Set(manifests.map(\.id))
    for manifest in manifests {
      for dependency in manifest.dependencies where !known.contains(dependency) {
        problems.append(.unknownDependency(service: manifest.id, missing: dependency))
      }
    }

    problems.append(contentsOf: cycles(in: manifests))
    problems.append(contentsOf: exclusivity(in: manifests, enabled: enabled))
    return problems
  }

  // MARK: - Pieces

  private static func validateEntitlements(
    _ manifest: ServiceManifest,
    secretKeys: Set<String>
  ) -> [ManifestProblem] {
    var problems: [ManifestProblem] = []

    for entitlement in manifest.entitlements {
      switch entitlement {
      case .readSettings(let keys), .writeSettings(let keys):
        // THE rule: no entitlement ever yields a credential. A service that needs to
        // check one asks the host to check it.
        for key in keys.sorted() where secretKeys.contains(key) {
          problems.append(.entitlementRequestsSecret(service: manifest.id, key: key))
        }

      case .readMessages, .sendMessages, .readContacts, .spawnProcess:
        // Available to built-ins. A manifest that is not built in asking for these is
        // not refused because the request is unreasonable (a bridge legitimately needs
        // to read messages) but because how a user would grant them is undecided, and
        // defaulting to "allowed" would decide it by accident.
        if !manifest.isBuiltIn {
          problems.append(
            .entitlementReservedForBuiltIns(
              service: manifest.id, entitlement: entitlement
            ))
        }

      case .receiveEvents, .network, .authenticateRequests, .ownStorage:
        break
      }
    }
    return problems
  }

  /// Nothing here checks that the permission EXISTS: the set is open by design, and a
  /// manifest naming one this binary does not know renders as its raw identifier rather than
  /// being refused. What is checked is that each declaration is usable: named once, and
  /// carrying the reason the whole list exists to show.
  private static func validatePermissions(_ manifest: ServiceManifest) -> [ManifestProblem] {
    var problems: [ManifestProblem] = []
    var seen: Set<PermissionID> = []
    for permission in manifest.permissions {
      if !seen.insert(permission.id).inserted {
        problems.append(
          .duplicatePermission(service: manifest.id, permission: permission.id))
      }
      if permission.purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        problems.append(
          .permissionWithoutPurpose(service: manifest.id, permission: permission.id))
      }
    }
    return problems
  }

  private static func validateForm(_ manifest: ServiceManifest) -> [ManifestProblem] {
    var problems: [ManifestProblem] = []
    let fields = manifest.fields
    var seen: Set<String> = []

    for field in fields {
      if !seen.insert(field.key).inserted {
        problems.append(.duplicateFieldKey(service: manifest.id, key: field.key))
      }

      switch field.kind {
      case .select(let options), .multiSelect(let options):
        if options.isEmpty {
          problems.append(.emptySelect(service: manifest.id, field: field.key))
        }
      default:
        break
      }

      // A condition naming a field that does not exist means the dependent field is
      // never shown or never disabled, which looks like a field someone forgot to implement.
      for condition in [field.visibleWhen, field.disabledWhen].compactMap({ $0 })
      where !fields.contains(where: { $0.key == condition.field }) {
        problems.append(
          .conditionReferencesUnknownField(
            service: manifest.id, field: condition.field
          ))
      }
    }
    problems.append(contentsOf: validateFieldSet(manifest))
    return problems
  }

  /// The field set against the form, in both directions, and each handle's type against its
  /// field's kind.
  ///
  /// What makes a key-path read mean "declared": the compiler refuses a field the set does
  /// not have, and this refuses a set that does not match the form. Required of a built-in
  /// only, because a field set is a Swift type and a manifest arriving as data has none.
  private static func validateFieldSet(_ manifest: ServiceManifest) -> [ManifestProblem] {
    let fields = manifest.fields
    guard let fieldSet = manifest.fieldSet else {
      return manifest.isBuiltIn && !fields.isEmpty
        ? [.fieldsWithoutFieldSet(service: manifest.id)] : []
    }
    var problems: [ManifestProblem] = []
    let handles = fieldSet.declared
    for field in fields {
      guard let handle = handles.first(where: { $0.key == field.key }) else {
        problems.append(.fieldWithoutHandle(service: manifest.id, field: field.key))
        continue
      }
      if !handle.codec.accepts(field.kind) {
        problems.append(.handleDoesNotReadKind(service: manifest.id, field: field.key))
      }
    }
    for handle in handles where !fields.contains(where: { $0.key == handle.key }) {
      problems.append(.handleWithoutField(service: manifest.id, field: handle.key))
    }
    return problems
  }

  /// The external programs a service needs. The entitlement and the download host must be
  /// declared because the permissions list is the only place a person sees that a service
  /// downloads and runs a binary; an unsigned binary with no checksums is bytes nothing verified.
  private static func validateTools(_ manifest: ServiceManifest) -> [ManifestProblem] {
    guard !manifest.tools.isEmpty else { return [] }

    var problems: [ManifestProblem] = []
    var seen: Set<String> = []

    var declaredHosts: Set<String> = []
    var spawnsProcesses = false
    for entitlement in manifest.entitlements {
      switch entitlement {
      case .network(let hosts): declaredHosts.formUnion(hosts)
      case .spawnProcess: spawnsProcesses = true
      default: break
      }
    }

    for tool in manifest.tools {
      if !tool.isWellFormed {
        problems.append(.malformedToolIdentifier(service: manifest.id, tool: tool.id))
      }
      if !seen.insert(tool.id).inserted {
        problems.append(.duplicateTool(service: manifest.id, tool: tool.id))
      }
      problems += toolProblems(
        of: tool, in: manifest, declaredHosts: declaredHosts, spawnsProcesses: spawnsProcesses)
    }
    return problems
  }

  /// What is wrong with one tool on its own, given what its manifest declares.
  private static func toolProblems(
    of tool: ManagedToolDescriptor, in manifest: ServiceManifest,
    declaredHosts: Set<String>, spawnsProcesses: Bool
  ) -> [ManifestProblem] {
    var found: [ManifestProblem] = []
    if tool.builds.isEmpty {
      found.append(.toolWithoutBuilds(service: manifest.id, tool: tool.id))
    }

    var architectures: Set<ToolArchitecture> = []
    for build in tool.builds where !architectures.insert(build.architecture).inserted {
      found.append(
        .duplicateToolBuild(
          service: manifest.id, tool: tool.id, architecture: build.architecture
        ))
    }

    if !spawnsProcesses {
      found.append(.toolWithoutSpawnProcess(service: manifest.id, tool: tool.id))
    }

    for host in tool.networkHosts.sorted() where !declaredHosts.contains(host) {
      found.append(
        .toolHostNotDeclared(
          service: manifest.id, tool: tool.id, host: host
        ))
    }

    // A source that signs every build it serves counts as checksums: a MacPorts archive
    // carries a signature the host checks with a key it already holds, so there is
    // nothing separate to declare.
    if tool.signature == .unsigned && tool.checksums == nil
      && !tool.source.authenticatesDownloads
    {
      found.append(.unverifiableTool(service: manifest.id, tool: tool.id))
    }

    // Refused rather than ignored: a recommendation that silently never applies is
    // indistinguishable from one that does.
    if tool.recommended != nil && !tool.supportsVersionSelection {
      found.append(
        .recommendedVersionNotAddressable(
          service: manifest.id, tool: tool.id
        ))
    }

    // A range is optional; one that is declared has to mean something, and is refused
    // rather than ignored for the same reason as the check above.
    if let compatible = tool.compatible {
      if !compatible.isSatisfiable {
        found.append(.incoherentVersionRange(service: manifest.id, tool: tool.id))
      }
      // The check that earns the field its keep. Move zrok's pin to 2.0.4 without moving
      // the ceiling and the build goes red here, rather than a tunnel that installs
      // cleanly and then cannot open a reserved share.
      if let recommended = tool.recommended, !compatible.contains(recommended.version) {
        found.append(
          .recommendedVersionOutsideCompatibleRange(service: manifest.id, tool: tool.id))
      }
    }
    return found
  }

  /// Depth-first cycle detection over declared dependencies.
  ///
  /// Duplicated from `ServiceRegistry.resolveStartOrder` deliberately: this runs at LOAD, on
  /// manifests, before any service is constructed, so a cycle is reported as a manifest
  /// problem alongside the others rather than as a thrown error during startup.
  private static func cycles(in manifests: [ServiceManifest]) -> [ManifestProblem] {
    let byID = Dictionary(manifests.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var problems: [ManifestProblem] = []
    var visited: Set<ServiceIdentifier> = []
    var visiting: Set<ServiceIdentifier> = []

    func visit(_ id: ServiceIdentifier, path: [ServiceIdentifier]) {
      if visited.contains(id) { return }
      if visiting.contains(id) {
        problems.append(.dependencyCycle(path + [id]))
        return
      }
      visiting.insert(id)
      for dependency in byID[id]?.dependencies ?? [] {
        visit(dependency, path: path + [id])
      }
      visiting.remove(id)
      visited.insert(id)
    }

    for manifest in manifests.sorted(by: { $0.id.rawValue < $1.id.rawValue }) {
      visit(manifest.id, path: [])
    }
    return problems
  }

  private static func exclusivity(
    in manifests: [ServiceManifest],
    enabled: Set<ServiceIdentifier>?
  ) -> [ManifestProblem] {
    guard let enabled else { return [] }

    var byCategory: [ServiceCategory: [ServiceIdentifier]] = [:]
    for manifest in manifests where enabled.contains(manifest.id) && manifest.category.isExclusive {
      byCategory[manifest.category, default: []].append(manifest.id)
    }

    return
      byCategory
      .filter { $0.value.count > 1 }
      .map {
        .exclusiveCategoryConflict(
          category: $0.key, services: $0.value.sorted { $0.rawValue < $1.rawValue })
      }
  }
}
