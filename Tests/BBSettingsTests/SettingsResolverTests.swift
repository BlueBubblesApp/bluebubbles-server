//  SettingsResolverTests
//  Layer precedence, one case at a time, with no database and no Keychain.
//
//  The order is the command line, the config file, the stored row, the declared default,
//  and every read shares it. The cases that matter most are the ones where a layer is
//  PRESENT and still passed over: an override the setting refuses, a row of the wrong type,
//  a secret the Keychain will not give up. Each of those has to fall through to the next
//  layer and say why, and none may read the Keychain when an override has already won,
//  because a Keychain read can raise a system access panel.

import Foundation
import Testing

@testable import BBSettings

/// Counts Keychain reads and answers each with a scripted outcome.
private final class SecretReads {
  var count = 0
  let answer: SecretRead

  init(_ answer: SecretRead = .absent) { self.answer = answer }

  func read() -> SecretRead {
    count += 1
    return answer
  }
}

@Suite("Settings resolver")
struct SettingsResolverTests {

  private func resolver(
    commandLine: [String: String] = [:], configFile: [String: String] = [:]
  ) -> SettingsResolver {
    SettingsResolver(commandLineValues: commandLine, configFileValues: configFile)
  }

  private func row(_ json: String, _ typeTag: String, secret: Bool = false) -> StoredValue {
    StoredValue(json: Data(json.utf8), typeTag: typeTag, isSecret: secret)
  }

  private var port: Setting<Int> { Settings.socketPort }
  private var portKey: String { Settings.socketPort.key }

  // MARK: - Precedence, every layer present

  @Test("Nothing anywhere gives the declared default, without a Keychain read")
  func defaultWhenNothingIsSet() {
    let reads = SecretReads()
    let resolution = resolver().resolve(port, stored: nil, readSecret: reads.read)
    #expect(resolution.resolved.value == port.defaultValue)
    #expect(resolution.resolved.source == .declaredDefault)
    #expect(resolution.observations.isEmpty)
    #expect(reads.count == 0)
  }

  @Test("A stored row of the declared type is the value")
  func storedBeatsDefault() {
    let resolution = resolver().resolve(
      port, stored: row("4321", Int.typeTag), readSecret: SecretReads().read)
    #expect(resolution.resolved.value == 4321)
    #expect(resolution.resolved.source == .persistedStore)
  }

  @Test("The config file beats the stored row")
  func configFileBeatsStored() {
    let resolution = resolver(configFile: [portKey: "2222"]).resolve(
      port, stored: row("4321", Int.typeTag), readSecret: SecretReads().read)
    #expect(resolution.resolved.value == 2222)
    #expect(resolution.resolved.source == .configFile)
  }

  @Test("The command line beats the config file and the stored row")
  func commandLineBeatsEverything() {
    let resolution = resolver(commandLine: [portKey: "3333"], configFile: [portKey: "2222"])
      .resolve(port, stored: row("4321", Int.typeTag), readSecret: SecretReads().read)
    #expect(resolution.resolved.value == 3333)
    #expect(resolution.resolved.source == .commandLine)
    #expect(resolution.observations.isEmpty)
  }

  // MARK: - A present layer passed over

  @Test("An override that does not parse falls through to the next layer, and says so")
  func unparseableOverrideFallsThrough() {
    let resolution = resolver(commandLine: [portKey: "not-a-port"], configFile: [portKey: "2222"])
      .resolve(port, stored: nil, readSecret: SecretReads().read)
    #expect(resolution.resolved.value == 2222)
    #expect(resolution.resolved.source == .configFile)
    #expect(
      resolution.observations == [
        .refusedOverride(layer: .commandLine, reason: "not a \(Int.typeTag)")
      ])
  }

  @Test("An unrecognized enum override names the accepted values")
  func enumOverrideRefusalListsChoices() {
    let resolution = resolver(commandLine: [Settings.authMode.key: "hybrid"])
      .resolve(Settings.authMode, stored: nil, readSecret: SecretReads().read)
    #expect(resolution.resolved.value == Settings.authMode.defaultValue)
    #expect(resolution.resolved.source == .declaredDefault)
    #expect(
      resolution.observations == [
        .refusedOverride(layer: .commandLine, reason: "not one of password, token, both")
      ])
  }

  @Test("An override outside the declared range falls through to the stored row")
  func outOfRangeOverrideFallsThrough() throws {
    let reason = try #require(port.rangeViolation(70_000))
    let resolution = resolver(commandLine: [portKey: "70000"]).resolve(
      port, stored: row("4321", Int.typeTag), readSecret: SecretReads().read)
    #expect(resolution.resolved.value == 4321)
    #expect(resolution.resolved.source == .persistedStore)
    #expect(resolution.observations == [.refusedOverride(layer: .commandLine, reason: reason)])
  }

  @Test("Both overrides refused are both reported, highest first")
  func bothOverridesRefused() {
    let resolution = resolver(commandLine: [portKey: "x"], configFile: [portKey: "y"])
      .resolve(port, stored: nil, readSecret: SecretReads().read)
    #expect(resolution.resolved.source == .declaredDefault)
    #expect(
      resolution.observations.map(\.layer) == [.commandLine, .configFile])
  }

  @Test("A stored row of another type gives the default and names what it found")
  func typeMismatchGivesDefault() {
    let resolution = resolver().resolve(
      port, stored: row("true", Bool.typeTag), readSecret: SecretReads().read)
    #expect(resolution.resolved.value == port.defaultValue)
    #expect(resolution.resolved.source == .declaredDefault)
    #expect(resolution.observations == [.storedTypeMismatch(found: Bool.typeTag)])
  }

  @Test("A stored row of the right type that will not decode gives the default, and says so")
  func undecodableRowGivesDefault() {
    let resolution = resolver().resolve(
      port, stored: row("{damaged", Int.typeTag), readSecret: SecretReads().read)
    #expect(resolution.resolved.value == port.defaultValue)
    #expect(resolution.resolved.source == .declaredDefault)
    #expect(resolution.observations.count == 1)
    if case .storedUndecodable = resolution.observations.first {
    } else {
      Issue.record("expected an undecodable-row observation, got \(resolution.observations)")
    }
  }

  // MARK: - Declared secrets

  @Test("An overridden secret is never read from the Keychain")
  func overriddenSecretSkipsTheKeychain() {
    let reads = SecretReads(.value("stored"))
    let resolution = resolver(commandLine: [Settings.password.key: "override"])
      .resolve(Settings.password, stored: nil, readSecret: reads.read)
    #expect(resolution.resolved.value == "override")
    #expect(resolution.resolved.source == .commandLine)
    #expect(reads.count == 0)
  }

  /// The legacy migration writes a secret to the Keychain and leaves the marker row out.
  @Test("A declared secret resolves from the Keychain with no marker row")
  func secretWithoutARow() {
    let resolution = resolver().resolve(
      Settings.password, stored: nil, readSecret: SecretReads(.value("hunter2")).read)
    #expect(resolution.resolved.value == "hunter2")
    #expect(resolution.resolved.source == .persistedStore)
  }

  @Test(
    "An empty, absent or unreadable secret resolves to the default",
    arguments: [SecretRead.value(""), .absent, .unreadable])
  func secretFallsBackToDefault(read: SecretRead) {
    let resolution = resolver().resolve(
      Settings.password, stored: row("", String.typeTag, secret: true),
      readSecret: SecretReads(read).read)
    #expect(resolution.resolved.value == Settings.password.defaultValue)
    #expect(resolution.resolved.source == .declaredDefault)
    #expect(resolution.observations.isEmpty)
  }

  /// A row marked secret under a setting not declared as one still reads the Keychain, and
  /// there an empty value is a value.
  @Test("A secret-marked row under a non-secret setting reads the Keychain")
  func secretMarkedRowReadsTheKeychain() {
    let reads = SecretReads(.value(""))
    let resolution = resolver().resolve(
      Settings.serverAddress, stored: row("", String.typeTag, secret: true),
      readSecret: reads.read)
    #expect(resolution.resolved.value == "")
    #expect(resolution.resolved.source == .persistedStore)
    #expect(reads.count == 1)
  }

  @Test("A non-secret setting with an ordinary row never reads the Keychain")
  func ordinaryRowSkipsTheKeychain() {
    let reads = SecretReads(.value("from-the-keychain"))
    let resolution = resolver().resolve(
      Settings.serverAddress, stored: row("\"https://example.com\"", String.typeTag),
      readSecret: reads.read)
    #expect(resolution.resolved.value == "https://example.com")
    #expect(reads.count == 0)
  }

  // MARK: - secret(_:)

  @Test("A secret read takes an override as given, without the Keychain")
  func secretOverrideIsTakenAsGiven() {
    let reads = SecretReads(.unreadable)
    let value = resolver(configFile: [Settings.password.key: "from-the-file"])
      .secret(Settings.password, readSecret: reads.read)
    #expect(value == "from-the-file")
    #expect(reads.count == 0)
  }

  @Test("A secret read tells unset from unreadable")
  func secretReadOutcomes() {
    let resolver = resolver()
    #expect(resolver.secret(Settings.password, readSecret: SecretReads(.value("")).read) == "")
    #expect(
      resolver.secret(Settings.password, readSecret: SecretReads(.absent).read)
        == Settings.password.defaultValue)
    #expect(resolver.secret(Settings.password, readSecret: SecretReads(.unreadable).read) == nil)
  }

  // MARK: - Dynamic keys

  private let fieldKey = "app.bluebubbles.test.field"

  @Test("A dynamic key's override wins, unparsed")
  func dynamicOverride() {
    let reads = SecretReads(.value("stored"))
    let value = resolver(commandLine: [fieldKey: "anything at all"])
      .string(forKey: fieldKey, stored: row("\"stored\"", String.typeTag), readSecret: reads.read)
    #expect(value == "anything at all")
    #expect(reads.count == 0)
  }

  @Test("A dynamic key reads its row as a string, whatever type it was stored as")
  func dynamicRowAsString() {
    let resolver = resolver()
    let reads = SecretReads()
    #expect(
      resolver.string(
        forKey: fieldKey, stored: row("\"eu\"", String.typeTag), readSecret: reads.read)
        == "eu")
    #expect(
      resolver.string(forKey: fieldKey, stored: row("true", Bool.typeTag), readSecret: reads.read)
        == "true")
    #expect(reads.count == 0)
  }

  @Test("A dynamic key's secret row reads the Keychain, and gives nil for absent or unreadable")
  func dynamicSecretRow() {
    let resolver = resolver()
    let marker = row("", String.typeTag, secret: true)
    #expect(
      resolver.string(forKey: fieldKey, stored: marker, readSecret: SecretReads(.value("")).read)
        == "")
    #expect(
      resolver.string(forKey: fieldKey, stored: marker, readSecret: SecretReads(.absent).read)
        == nil)
    #expect(
      resolver.string(forKey: fieldKey, stored: marker, readSecret: SecretReads(.unreadable).read)
        == nil)
  }

  /// The shape the legacy migration leaves a secret in: Keychain only.
  @Test("A dynamic key with no row still finds a non-empty secret in the Keychain")
  func dynamicSecretWithoutARow() {
    let resolver = resolver()
    #expect(
      resolver.string(forKey: fieldKey, stored: nil, readSecret: SecretReads(.value("tk")).read)
        == "tk")
    #expect(
      resolver.string(forKey: fieldKey, stored: nil, readSecret: SecretReads(.value("")).read)
        == nil)
    #expect(
      resolver.string(forKey: fieldKey, stored: nil, readSecret: SecretReads(.absent).read)
        == nil)
  }

  // MARK: - Presence

  @Test("The command line is the override reported when both layers name a key")
  func overrideLayerOrder() {
    let both = resolver(commandLine: [fieldKey: "a"], configFile: [fieldKey: "b"])
    #expect(both.override(forKey: fieldKey)?.raw == "a")
    #expect(both.override(forKey: fieldKey)?.source == .commandLine)
    #expect(resolver(configFile: [fieldKey: "b"]).override(forKey: fieldKey)?.source == .configFile)
    #expect(resolver().override(forKey: fieldKey) == nil)
  }

  @Test("A key has a value when an override or a row holds one, and only then")
  func hasValue() {
    #expect(!resolver().hasValue(forKey: portKey, stored: nil))
    #expect(resolver().hasValue(forKey: portKey, stored: row("1", Int.typeTag)))
    #expect(resolver(commandLine: [portKey: "1"]).hasValue(forKey: portKey, stored: nil))
    #expect(resolver(configFile: [portKey: "1"]).hasValue(forKey: portKey, stored: nil))
  }
}

extension SettingsResolver.Observation {
  /// The override layer this observation is about, if it is about one.
  fileprivate var layer: SettingSource? {
    if case .refusedOverride(let layer, _) = self { return layer }
    return nil
  }
}
