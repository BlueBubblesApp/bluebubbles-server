//  ProxyManifestDispatchTests
//  Every connection method declares its own manifest, and declares the entitlement it needs.
//
//  **The bug this suite guards against is unrepresentable by construction, and that is worth
//  recording rather than deleting.** An abstract `manifest` on a base class
//  (`fatalError("… is abstract …")`) takes the whole app down at startup, and it IS
//  reachable: a scope built in a protocol extension resolves `Self.manifest` STATICALLY,
//  against the type that declared the conformance (the base) rather than dynamically to the
//  subclass. Anything reading a core setting through the scope traps.
//  "Local Network" hits it first, because it needs `socket_port` before it can publish
//  anything, which makes the simplest connection method the one that crashes on launch.
//
//  `ProxyService<Method>` has no abstract member to reach and no override to forget: a method
//  that does not supply a manifest does not compile, and `ProxyHost` carries the manifest as a
//  stored property so there is no `Self` to bind to the wrong type. The dispatch assertion is
//  therefore gone; it is now a property of the type system rather than something to test.
//
//  What remains is what the type system does NOT check: that the six manifests are distinct,
//  and that each declares the entitlement its code relies on.

import BBBuiltIns
import BBProxy
import BBServiceKit
import BBTestCore
import Testing

@testable import BBHandlers
@testable import BBInterfaces
@testable import BlueBubblesServerCore

@Suite("Connection method manifests")
struct ProxyManifestDispatchTests {

  /// Held as `any ProxyMethod.Type`, which is all `ProxyService` ever needs of them.
  private static let methods: [(String, any ProxyMethod.Type)] = [
    ("LAN", LANMethod.self),
    ("Custom URL", DynamicDNSMethod.self),
    ("ngrok", NgrokMethod.self),
    ("Cloudflare", CloudflareMethod.self),
    ("zrok", ZrokMethod.self),
    ("Tailscale", TailscaleMethod.self),
  ]

  @Test("Every connection method declares a manifest in the right category")
  func manifestsAreWellFormed() {
    for (label, method) in Self.methods {
      let manifest = method.manifest
      #expect(!manifest.id.rawValue.isEmpty, "\(label) has an empty manifest id")
      #expect(manifest.category == .reverseProxy, "\(label) is not a connection method")
    }
  }

  @Test("Connection method identifiers are distinct")
  func identifiersAreDistinct() {
    // They are the exclusive category's keys: two methods sharing an id would make
    // `canRun` admit both, and two tunnels would race to publish `server_address`.
    let ids = Self.methods.map { $0.1.manifest.id.rawValue }
    #expect(Set(ids).count == ids.count, "duplicate manifest ids: \(ids)")
  }

  @Test("Every connection method may read the port it forwards to")
  func allDeclarePortEntitlement() {
    // `ProxyHost.forwardedPort()` reads `socket_port` through the scope, which only succeeds
    // if the manifest asked for it. A method missing this reads the default 1234 no matter
    // what the user set, and publishes an address nothing is listening on.
    for (label, method) in Self.methods {
      let reads = method.manifest.entitlements.contains { entitlement in
        if case .readSettings(let keys) = entitlement { return keys.contains("socket_port") }
        return false
      }
      #expect(reads, "\(label) cannot read socket_port")
    }
  }

  /// The registry keys on `Service.id`, which comes from the manifest. Each specialization of
  /// the generic is a distinct type, so this is what confirms the six register separately
  /// rather than collapsing onto one.
  @Test("Each specialization carries its own service id")
  func specializationsAreDistinctServices() {
    let ids = [
      ProxyService<LANMethod>.id, ProxyService<DynamicDNSMethod>.id,
      ProxyService<NgrokMethod>.id, ProxyService<CloudflareMethod>.id,
      ProxyService<ZrokMethod>.id, ProxyService<TailscaleMethod>.id,
    ]
    #expect(Set(ids).count == 6)
  }
}

@Suite("Provider identifiers")
struct ProviderIdentifierTests {

  static let identifiersPassedIn = PolicyRule(
    rule: "BBProxy names no connection method: each provider is handed its method's manifest "
      + "identifier by the composition root.",
    fix: "Take an `identifier:` parameter and pass `host.manifest.id` from the method.",
    home: "Sources/BBProxy/Tunnels.swift, the note above the factories in `Tunnels`")

  /// A provider names itself by its connection method's manifest identifier. The LAN one
  /// said `proxy.lan-url`, which no manifest has, so every line it logged named a method
  /// that does not exist; a second spelling of each identifier in `BBProxy` was the same bug
  /// waiting for a rename.
  @Test("BBProxy spells no service identifier of its own")
  func noIdentifierLiteralsInBBProxy() throws {
    let files = try SourceScanner.swiftFiles(under: "Sources/BBProxy", minimum: 10)
    let offenses = SourceScanner.offenses(in: files) { _, line in
      line.code.contains("ServiceIdentifier(\"")
    }
    #expect(offenses.isEmpty, Self.identifiersPassedIn.comment(offenses))
  }

  @Test("A provider carries the identifier it is handed")
  func providersCarryTheirManifest() {
    #expect(
      LANProxy(identifier: BuiltInManifests.ID.proxyLAN, port: 1234) { nil }.identifier
        == BuiltInManifests.ID.proxyLAN)
  }
}
