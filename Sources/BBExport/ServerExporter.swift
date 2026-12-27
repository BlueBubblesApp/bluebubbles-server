//  ServerExporter
//  Writes the selected sections into a ZIP.
//
//  One JSON file per section plus `export.json`, flat, so the archive can be opened and
//  read by a person. That is a deliberate property and not an accident of convenience: an
//  export somebody cannot inspect is one they have to trust, and the whole point of the
//  per-section checkboxes is that they are deciding what leaves the machine.
//
//  **Only the sealed sections are opaque** (`ExportSection.isSealed`), and only because they
//  are encrypted; see `SecretsEnvelope` for why the server password is both the gate and the
//  key, and why a server without one cannot produce those members at all. `secrets.enc`
//  carries the secrets and the confidential values, a tunnel's hostname among them;
//  `SettingPortability.Route` says which file each key goes to, and `ExportedKeys` says
//  which keys there are. The other two carry what `CredentialVault` reads from the Keychain.
//
//  **A ticked credential section with nothing to carry is refused, not written empty.** An
//  empty webhooks list is a real answer and restores as one; an empty Firebase section
//  would restore as nothing, or, read as "replace", as disconnecting the server it is
//  restored onto. Either way the person would believe they had a backup of something they
//  do not.

import BBAppStore
import BBAuth
import BBContacts
import BBCore
import BBPersistence
import BBServiceKit
import BBSettings
import Foundation
import GRDB
import Logging

package struct ServerExporter: Sendable {

  private let database: AppDatabase
  private let settings: SettingsStore
  private let keys: ExportedKeys
  private let credentials: (any CredentialVault)?
  private let webhookSigningKeys: WebhookSigningKeyring?
  private let logger: Logger
  private let serverVersion: String

  /// - Parameter services: the manifests whose fields an export carries. See `ExportedKeys`.
  /// - Parameter credentials: where the Firebase documents and the TLS certificate are read
  ///   from. Nil only where neither section is exported; ticking one without it is refused.
  /// - Parameter webhookSigningKeys: where webhook signing secrets are read from, on the same
  ///   terms.
  package init(
    database: AppDatabase, settings: SettingsStore, services: [ServiceManifest],
    credentials: (any CredentialVault)? = nil,
    webhookSigningKeys: WebhookSigningKeyring? = nil,
    serverVersion: String, logger: Logger
  ) {
    self.database = database
    self.settings = settings
    self.keys = ExportedKeys(services: services)
    self.credentials = credentials
    self.webhookSigningKeys = webhookSigningKeys
    self.serverVersion = serverVersion
    self.logger = logger
  }

  package enum Failure: BBError, Equatable, CustomStringConvertible {
    /// A credential section was ticked and this server holds nothing for it.
    case nothingToExport(ExportSection)
    /// The TLS section was ticked and the certificate is one this server generated.
    case certificateGeneratedHere
    /// A credential section was ticked on an exporter built without a vault.
    case noCredentialVault(ExportSection)

    package var code: String {
      switch self {
      case .nothingToExport: "export.nothing_to_export"
      case .certificateGeneratedHere: "export.certificate_generated_here"
      case .noCredentialVault: "export.no_credential_vault"
      }
    }
    package var domain: Subsystem { .export }
    package var title: String { "The export was not written" }
    /// The CLI prints this, so it is the same sentence the app shows.
    package var description: String { body }

    package var body: String {
      switch self {
      case .nothingToExport(let section):
        "This server has no \(section.title.lowercased()) to export. Untick "
          + "\"\(section.title)\" and export again."
      case .certificateGeneratedHere:
        "This server's TLS certificate is one it generated for itself, so it is not "
          + "exported: a new one is generated wherever the export is restored. Untick "
          + "\"\(ExportSection.tlsCertificate.title)\" and export again."
      case .noCredentialVault(let section):
        "\"\(section.title)\" cannot be exported from here, because nothing can read the "
          + "Keychain items it is kept in."
      }
    }
  }

  /// What one export produced, for a caller that has to report it.
  package struct Report: Sendable {
    package let url: URL
    package let sections: [ExportSection]
    package let counts: [ExportSection: Int]
  }

  /// Writes an archive of `sections` into `directory`.
  ///
  /// - Parameter serverPassword: required when a sealed section is selected and ignored
  ///   otherwise. An empty one with a sealed section selected is refused rather than
  ///   downgraded to an export without it: silently dropping the section somebody ticked is
  ///   how a person ends up believing they have a backup of something they do not.
  package func export(
    sections: Set<ExportSection>, to directory: URL, serverPassword: String = "",
    at moment: Date = Date()
  ) async throws -> Report {
    // The gate, and it is two questions rather than one. "Is a password set" decides
    // whether secrets may leave at all; "is this that password" decides whether the person
    // asking is entitled to them. Checking only the first would let anybody with a shell on
    // this Mac encrypt the credentials under a password of their choosing and walk away
    // with a file they can open — which is the export granting an ability the server did
    // not already give them.
    if sections.contains(where: \.isSealed) {
      let stored = await settings.secret(Settings.password)?.unsafeStringValue() ?? ""
      guard !stored.isEmpty else { throw SecretsEnvelope.Failure.noServerPassword }
      // Constant time, through the type that already does it. The comparison is against a
      // credential, and the fact that a timing leak here would be hard to exploit is not a
      // reason to write the version that has one.
      guard PasswordDigest(stored).constantTimeEquals(serverPassword) else {
        throw SecretsEnvelope.Failure.wrongPassword
      }
    }

    let stagingRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-export-\(UUID().uuidString)", isDirectory: true)
    let staging = stagingRoot.appendingPathComponent("content", isDirectory: true)
    try FileManager.default.createDirectory(
      at: stagingRoot, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    try FileManager.default.createDirectory(
      at: staging, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    // The staging directory holds the same material as the archive, in the clear apart from
    // the sealed member. It goes whatever happens.
    defer { try? FileManager.default.removeItem(at: stagingRoot) }

    let ordered = ExportSection.allCases.filter(sections.contains)
    var counts: [ExportSection: Int] = [:]

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601

    for section in ordered {
      let (data, count) = try await payload(
        for: section, encoder: encoder, password: serverPassword)
      try data.write(to: staging.appendingPathComponent(section.fileName), options: .atomic)
      counts[section] = count
    }

    let manifest = ExportManifest(
      serverVersion: serverVersion, createdAt: moment, sections: ordered)
    try encoder.encode(manifest)
      .write(to: staging.appendingPathComponent("export.json"), options: .atomic)

    // Build the ZIP inside the private `0700` directory and lock its mode to `0600` BEFORE
    // publishing it at `destination`, eliminating any world-readable creation window.
    let stagedArchive = stagingRoot.appendingPathComponent("export.zip")
    try await ZipArchive.create(contentsOf: staging, into: stagedArchive)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: stagedArchive.path)

    let destination = directory.appendingPathComponent(ExportManifest.fileName(at: moment))
    if FileManager.default.fileExists(atPath: destination.path) {
      _ = try FileManager.default.replaceItemAt(destination, withItemAt: stagedArchive)
    } else {
      try FileManager.default.moveItem(at: stagedArchive, to: destination)
    }

    let size =
      (try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size]
      as? Int ?? 0
    // Counts and section names only. What is IN an export is the person's data, and a
    // support log is not the place for any of it.
    logger.info(
      "Wrote a server export",
      metadata: [
        "sections": .string(ordered.map(\.rawValue).joined(separator: ",")),
        "bytes": .stringConvertible(size),
      ])
    return Report(url: destination, sections: ordered, counts: counts)
  }

  // MARK: - Sections

  private func payload(
    for section: ExportSection, encoder: JSONEncoder, password: String
  ) async throws -> (Data, Int) {
    switch section {
    case .settings:
      let rows = await portableSettings()
      return (try encoder.encode(rows), rows.count)

    case .webhooks, .scheduledMessages, .devices, .clientBackups:
      // Each one table, read by the module that owns it, in the archive's own keys; see
      // `ArchivedTable`.
      let table = try Self.table(for: section)
      return try await database.read { db in try table.export(from: db, encoder: encoder) }

    case .contacts, .accessControl:
      // Read by the module that owns the tables; see `ArchiveContributor`.
      let contributor = try Self.contributor(for: section)
      let rows = try await database.read { db in try contributor.archive(from: db) }
      return (try encoder.encode(rows), contributor.recordCount(in: rows))

    case .secrets:
      let values = await sealedValues()
      let sealed = try SecretsEnvelope.seal(
        try encoder.encode(values), for: section, withServerPassword: password)
      return (try encoder.encode(sealed), values.count)

    case .firebaseCredentials:
      guard let credentials else { throw Failure.noCredentialVault(section) }
      guard let documents = try await credentials.firebaseCredentials(),
        documents.documentCount > 0
      else { throw Failure.nothingToExport(section) }
      let sealed = try SecretsEnvelope.seal(
        try encoder.encode(documents), for: section, withServerPassword: password)
      return (try encoder.encode(sealed), documents.documentCount)

    case .webhookSigningSecrets:
      guard let webhookSigningKeys else { throw Failure.noCredentialVault(section) }
      // By Keychain reference, which the `webhooks` section's rows carry.
      let secrets = try await WebhookRepository(database: database, keyring: webhookSigningKeys)
        .signingSecrets()
      guard !secrets.isEmpty else { throw Failure.nothingToExport(section) }
      let sealed = try SecretsEnvelope.seal(
        try encoder.encode(secrets), for: section, withServerPassword: password)
      return (try encoder.encode(sealed), secrets.count)

    case .tlsCertificate:
      guard let credentials else { throw Failure.noCredentialVault(section) }
      switch try await credentials.tlsCertificate() {
      case .absent:
        throw Failure.nothingToExport(section)
      case .generatedByThisServer:
        throw Failure.certificateGeneratedHere
      case .supplied(let certificate):
        let sealed = try SecretsEnvelope.seal(
          try encoder.encode(certificate), for: section, withServerPassword: password)
        return (try encoder.encode(sealed), 1)
      }
    }
  }

  /// Every value that travels in the clear, a declared setting read through its own
  /// declaration.
  ///
  /// `AnySetting.read` rather than the stored row, and the difference decides two things.
  ///
  /// It keeps the TYPE: a port read as a display string comes back as `"8080"`, writing
  /// that elsewhere stores a String where an `Int` was declared, and the setting then reads
  /// as its default with nothing saying why. `SettingBox` is the declaration's own
  /// vocabulary, so the value that goes out is the value that comes back.
  ///
  /// And it carries EFFECTIVE values, including ones never explicitly set. A restore should
  /// leave the target looking like the source; reading only stored rows would leave a
  /// target's own non-default value in place wherever the source sat at its default, which
  /// is a server matching neither machine.
  ///
  /// A service's field has no default to carry: unset means "no value", so only a stored,
  /// non-empty one goes out. Writing an empty one back would turn "never configured" into
  /// "configured as empty", which `ServiceSettingsBridge.seedDefaults` then declines to fill.
  /// `disabled_services` goes out empty too, because empty is a real answer there: somebody
  /// switched everything on.
  private func portableSettings() async -> [String: SettingValueBox] {
    var exported: [String: SettingValueBox] = [:]
    for entry in keys.entries where entry.route == .settingsFile {
      switch entry.origin {
      case .declared(let setting):
        exported[entry.key] = SettingValueBox(await setting.read(settings))
      case .field:
        guard let value = await settings.string(forKey: entry.key), !value.isEmpty else {
          continue
        }
        exported[entry.key] = SettingValueBox(.string(value))
      case .enablement:
        guard await settings.hasValue(Settings.disabledServices) else { continue }
        exported[entry.key] = SettingValueBox(
          .string(await settings.get(Settings.disabledServices).rawValue))
      }
    }
    return exported
  }

  /// The secrets and the confidential values, read once, for sealing.
  ///
  /// `string(forKey:)` resolves a secret through the Keychain, so this is the one place in
  /// this module that materializes one — and it exists only to hand the values straight to
  /// `SecretsEnvelope.seal`. Nothing logs them and nothing keeps them. An unset one is left
  /// out, which is why the importer refuses an empty value: no export asks to clear one.
  private func sealedValues() async -> [String: String] {
    var values: [String: String] = [:]
    for entry in keys.entries where entry.route == .sealed {
      let value: String?
      switch entry.origin {
      // Through the declaration, which reads a declared secret from the Keychain as `get`
      // does: the string-keyed door is for a manifest's own keys.
      case .declared(let setting): value = await setting.read(settings).stringValue
      case .field, .enablement: value = await settings.string(forKey: entry.key)
      }
      guard let value, !value.isEmpty else { continue }
      values[entry.key] = value
    }
    return values
  }
}

/// A `SettingBox` on disk: the value and which of the four kinds it is.
///
/// `SettingBox` is not `Codable` and should not become so for this — it is the settings
/// layer's in-memory vocabulary, and an archive format is not a reason to give it a wire
/// shape. This is that shape, here, where the format lives.
package struct SettingValueBox: Codable, Sendable, Equatable {
  package enum Kind: String, Codable, Sendable { case bool, int, double, string }

  package let kind: Kind
  package let value: String

  package init(_ box: SettingBox) {
    switch box {
    case .bool(let value): (kind, self.value) = (.bool, value ? "true" : "false")
    case .int(let value): (kind, self.value) = (.int, String(value))
    case .double(let value): (kind, self.value) = (.double, String(value))
    case .string(let value): (kind, self.value) = (.string, value)
    }
  }

  /// Back to a box, or nil when the text does not parse as the kind it claims.
  ///
  /// Nil rather than a substituted default: a malformed entry in somebody's archive is
  /// something to report and skip, not to quietly replace with a value they never chose.
  package var box: SettingBox? {
    switch kind {
    case .bool: Bool(value).map(SettingBox.bool)
    case .int: Int(value).map(SettingBox.int)
    case .double: Double(value).map(SettingBox.double)
    case .string: .string(value)
    }
  }
}

extension ServerExporter {

  /// The sections whose tables another module owns, and the module that reads and writes them.
  ///
  /// The whole of what this module knows about those tables: not one of their names.
  /// `ArchiveContributionTests` holds each contributor's tables to its schema.
  static let contributors: [ExportSection: any ArchiveContributor.Type] = [
    .contacts: ContactsArchive.self,
    .accessControl: AccessControlArchive.self,
  ]

  static func contributor(for section: ExportSection) throws -> any ArchiveContributor.Type {
    guard let contributor = contributors[section] else {
      throw ArchiveContributionError.noContributor(section.rawValue)
    }
    return contributor
  }

  /// The sections that are one table as an array of archive rows, each table read and written
  /// by the module that owns it. Never the storage record: see `ArchivedTable`.
  static let tables: [ExportSection: ArchivedTable] = [
    .webhooks: InterfacesArchive.webhooks,
    .scheduledMessages: InterfacesArchive.scheduledMessages,
    .devices: InterfacesArchive.devices,
    .clientBackups: InterfacesArchive.backups,
  ]

  static func table(for section: ExportSection) throws -> ArchivedTable {
    guard let table = tables[section] else {
      throw ArchiveContributionError.noContributor(section.rawValue)
    }
    return table
  }

  /// Every module whose tables a section carries as rows, which accounts for each table of
  /// its schema as carried or left out.
  static let accounts: [any ArchiveAccounting.Type] = [
    ContactsArchive.self, AccessControlArchive.self, InterfacesArchive.self,
  ]

  /// The schemas no section carries as rows, by `schemaNamespace`, and each of their tables
  /// with what happens to it instead.
  ///
  /// With `accounts`, this covers every schema the server builds, and
  /// `ArchiveContributionTests` fails one that neither names: a new schema, or a new table in
  /// one of these, is a decision about backups that somebody has to make.
  static let unarchivedSchemas: [String: [String: String]] = [
    "settings": [
      "setting":
        "Carried key by key, never as rows: the settings section and the sealed secrets hold "
        + "what `ExportedKeys` lists, and a row describing the server it came from (its "
        + "address, its migration state) stays behind."
    ],
    "metrics": [
      "metric_minute":
        "Traffic counts for THIS server's last thirty days; restored onto another, Home would "
        + "chart activity that never reached it.",
      "availability_span":
        "When THIS server and its helpers were up; another machine's uptime is not its own.",
    ],
    "audit": [
      "audit_event":
        "The record of what was done to this server. An export must not carry it off and a "
        + "restore must not write history into another server's log."
    ],
    "mcp": [
      "mcp_client":
        "Each row is an access token this server issued to one assistant: a credential no "
        + "section carries. The assistant is given a new token on the server it moves to."
    ],
  ]
}

/// A section reached a contributor or table path with nothing registered for it: a wiring
/// mistake in this module, which a test of either direction finds.
enum ArchiveContributionError: BBError, Equatable {
  case noContributor(String)

  var code: String { "export.no_contributor" }
  var domain: Subsystem { .export }
  var title: String { "This section cannot be exported" }
  var body: String {
    switch self {
    case .noContributor(let section):
      "No module is registered to read or write the \(section) section."
    }
  }
}
