//  ServiceSettingsDeclarationTests
//  What each service reads and writes of the CORE settings, held to what its manifest declares.
//
//  `ScopedSettings` checks a declaration at the moment of the read, which finds a missing one
//  only on the path that runs: a read in a branch the tests never take, or in a `health`
//  getter nothing asks for, ships undeclared and answers the default. This reads every service
//  the other way, from the source: each `get`, `valueOrDefault`, `set` and `trySet` of a core
//  setting under `Composition/Services/` (and in `TLSProvisioning`, which the HTTP service
//  drives), against the manifest of the service whose file it is in.
//
//  A service's OWN fields are not scanned: they are read by key path into the manifest's field
//  set (`ManifestField`), so an undeclared one does not compile, and `ManifestValidator` holds
//  the set to the form. A core `Setting` has no such root to hang a key path on, which is why
//  this scan remains for it.

import BBBuiltIns
import BBServiceKit
import BBSettings
import BBTestCore
import BlueBubblesServerCore
import Foundation
import Testing

@Suite("Service settings declarations")
struct ServiceSettingsDeclarationTests {

  static let declared = PolicyRule(
    rule: "Every core setting a service reads or writes is in its manifest's entitlements.",
    fix: "Add the setting to the `readSettings` or `writeSettings` entitlement in the "
      + "service's manifest.",
    home: "Sources/BBServiceKit/ScopedSettings.swift")

  /// Files whose reads belong to a manifest the file does not name itself.
  static let owners: [String: [ServiceManifest]] = [
    "TLSProvisioning.swift": [BuiltInManifests.http]
  ]

  /// Swift names whose letters are not their storage key's.
  static let aliases: [String: String] = [
    "enableFaceTimePrivateAPI": Settings.enableFaceTimePrivateAPI.key
  ]

  /// `ProxyHost`'s helpers read a core setting on behalf of the method that CALLS them, so
  /// the read is checked against each caller's manifest rather than all six.
  static let proxyHostHelpers: [(call: String, function: String, key: String)] = [
    ("host.forwardedPort()", "func forwardedPort()", Settings.socketPort.key),
    ("host.originUsesTLS()", "func originUsesTLS()", Settings.useCustomCertificate.key),
  ]

  /// Word boundaries as a programmer reads them. The default, Unicode's, does not break
  /// between `host.` and `own`, so `\bown` would miss every call through a receiver.
  static func regex(_ pattern: String) throws -> Regex<AnyRegexOutput> {
    try Regex(pattern).wordBoundaryKind(.simple)
  }

  /// The ranges of `file`'s code that are a `ProxyHost` helper's body, whose reads are
  /// attributed to the helper's callers instead.
  static func helperBodies(in code: String) -> [Range<String.Index>] {
    proxyHostHelpers.compactMap { helper in
      guard let start = code.range(of: helper.function),
        let end = code.range(of: "\n  }\n", range: start.upperBound..<code.endIndex)
      else { return nil }
      return start.lowerBound..<end.upperBound
    }
  }

  /// The manifests a file's reads are checked against: the one it names, or all six
  /// connection methods for the generic that drives them.
  static func manifests(for file: SourceFile) throws -> [ServiceManifest]? {
    if let owners = owners[file.name] { return owners }
    if file.code.contains("static var manifest: ServiceManifest { Method.manifest }") {
      return BuiltInManifests.all.filter { $0.category == .reverseProxy }
    }
    let named = try Regex(#"manifest(?:: ServiceManifest \{|\s*=)\s*BuiltInManifests\.(\w+)"#)
    guard let match = file.code.firstMatch(of: named), let name = match[1].substring else {
      return nil
    }
    let manifest = try #require(
      BuiltInManifests.all.first {
        normalized(String($0.id.rawValue.split(separator: ".").last!)) == normalized(String(name))
      },
      "no built-in manifest matches BuiltInManifests.\(name)")
    return [manifest]
  }

  /// `enableFaceTimePrivateAPI` and `enable_facetime_private_api` both normalize to the
  /// same letters, which is how a Swift name is matched to its storage key here.
  static func normalized(_ name: String) -> String {
    name.lowercased().filter { $0.isLetter || $0.isNumber }
  }

  static func key(forSettingNamed name: String) -> String? {
    aliases[name] ?? Settings.all.first { normalized($0.key) == normalized(name) }?.key
  }

  static func scope(_ manifest: ServiceManifest) -> SettingsScope {
    SettingsScope(
      owner: manifest.id, entitlements: manifest.entitlements,
      secretKeys: BuiltInManifests.secretKeys, isBuiltIn: manifest.isBuiltIn)
  }

  static func files() throws -> [SourceFile] {
    try SourceScanner.swiftFiles(
      under: "Sources/BlueBubblesServerCore/Composition/Services", minimum: 25)
      + [try SourceScanner.file("Sources/BlueBubblesServerCore/Composition/TLSProvisioning.swift")]
  }

  @Test("Every core setting a service touches is declared on its manifest")
  func coreSettingsAreDeclared() throws {
    let access = try Self.regex(#"\.(get|valueOrDefault|set|trySet)\(\s*Settings\.(\w+)"#)
    var offenders: [String] = []
    var checked = 0
    for file in try Self.files() {
      let helpers = Self.helperBodies(in: file.code)
      let uses = file.code.matches(of: access).filter { use in
        !helpers.contains { $0.contains(use.range.lowerBound) }
      }
      if let manifests = try Self.manifests(for: file) {
        for helper in Self.proxyHostHelpers where file.code.contains(helper.call) {
          for manifest in manifests {
            checked += 1
            if !Self.scope(manifest).canRead(helper.key) {
              offenders.append(
                "\(file.path): \(manifest.id) calls \(helper.call), which reads \(helper.key), "
                  + "undeclared")
            }
          }
        }
      }
      guard !uses.isEmpty else { continue }
      guard let manifests = try Self.manifests(for: file) else {
        offenders.append("\(file.path): touches settings and names no manifest; add it to `owners`")
        continue
      }
      for use in uses {
        let verb = String(use[1].substring!)
        let name = String(use[2].substring!)
        guard let key = Self.key(forSettingNamed: name) else {
          offenders.append("\(file.path): Settings.\(name) matches no declared key")
          continue
        }
        let isWrite = verb == "set" || verb == "trySet"
        for manifest in manifests {
          checked += 1
          let scope = Self.scope(manifest)
          let allowed = isWrite ? scope.canWrite(key) : scope.canRead(key)
          if !allowed {
            offenders.append(
              "\(file.path): \(manifest.id) \(isWrite ? "writes" : "reads") \(key) undeclared")
          }
        }
      }
    }
    // The scan has to have found the reads it exists for, or it is passing on an empty tree.
    #expect(checked >= 30, "only \(checked) settings accesses were checked")
    #expect(offenders.isEmpty, Self.declared.comment(offenders))
  }

  @Test("Every connection method declares the address it publishes")
  func everyMethodDeclaresThePublish() {
    // `ServerAddressPublisher` writes `server_address` through the method's scope, which the
    // scan above cannot see because the write is spelled inside the publisher.
    for manifest in BuiltInManifests.all where manifest.category == .reverseProxy {
      #expect(
        Self.scope(manifest).canWrite(Settings.serverAddress.key), "\(manifest.id) cannot publish")
    }
  }
}

/// What an override may name: every key any of the four declarations produces.
@Suite("Settings catalog")
struct SettingsCatalogTests {

  @Test("It knows a key from each place keys are declared")
  func knowsEveryKind() {
    #expect(SettingsCatalog.knows(Settings.socketPort.key))
    #expect(SettingsCatalog.knows(Settings.disabledServices.key))
    #expect(SettingsCatalog.knows(Features.findMy.key))
    #expect(SettingsCatalog.knows(Settings.Legacy.headless.key))
    #expect(
      SettingsCatalog.knows(BuiltInManifests.ngrok.storageKey(for: \NgrokFields.region)))
    #expect(
      SettingsCatalog.knows(ServiceSettingsBridge.preparedStampKey(for: BuiltInManifests.ngrok)))
  }

  @Test("A misspelt key is unknown, and the report names only keys")
  func refusesMisspellings() {
    #expect(!SettingsCatalog.knows("sockt_port"))
    #expect(
      SettingsCatalog.unknownKeys(in: ["sockt_port": "1", "socket_port": "2", "pasword": "x"])
        == ["pasword", "sockt_port"])
  }
}
