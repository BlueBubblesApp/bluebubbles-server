//  ManifestFieldParseTests
//  What a service's own field reads as, for every stored spelling a person can produce.
//
//  A stored field is text whatever its kind: the form writes what was typed, `--set` and the
//  config file write what was passed, and nothing is normalized on the way in. So the value a
//  service acts on is decided entirely at the read, and two reads that parse the same text
//  differently are two answers to "is this configured". The expectations below are literal,
//  not computed by the code under test, so a read that changes what any spelling means
//  fails here rather than in a tunnel that will not start.
//
//  Each table goes through the real store and the real manifest, so the storage key, the
//  scope's ownership check and the parse are all on the path.

import BBAudit
import BBMCP
import BBServiceKit
import BBSettings
import BBTestSupport
import Foundation
import Testing

@testable import BBBuiltIns
@testable import BlueBubblesServerCore

@Suite("Manifest field parsing")
struct ManifestFieldParseTests {

  /// Every spelling a table is checked against. `nil` is a field never written.
  static let spellings: [String?] = [
    nil, "", " ", "true", "TRUE", " yes ", "1", "no", "0", "false", "garbage", "42", " 42 ",
    "\t42", "42\n", "4 2", "+7", "-5", "0x10", "1e3", "99999",
  ]

  /// Writes `raw` as `manifest`'s `field` (or leaves it unset) and returns what `read` makes
  /// of it through a fresh scope.
  static func read<Result>(
    _ raw: String?, field: String, of manifest: ServiceManifest,
    _ body: (ScopedSettings) async -> Result
  ) async throws -> Result {
    let store = try await TestSettings.store(secrets: InMemorySecretStore())
    if let raw {
      try await store.set(raw, forKey: manifest.storageKey(for: field))
    }
    return await body(
      ScopedSettings(store: store, manifest: manifest, secretKeys: Settings.secretKeys))
  }

  /// One table: what each spelling of `spellings` reads as, in the same order.
  static func check<Result: Equatable>(
    _ expected: [Result], field: String, of manifest: ServiceManifest,
    _ body: (ScopedSettings) async -> Result
  ) async throws {
    #expect(expected.count == spellings.count, "a table must answer every spelling")
    for (raw, want) in zip(spellings, expected) {
      let got = try await read(raw, field: field, of: manifest, body)
      #expect(got == want, "\(String(reflecting: raw)) read as \(got), expected \(want)")
    }
  }

  @Test("A text field reads exactly what is stored, and empty when unset")
  func text() async throws {
    try await Self.check(
      [
        "", "", " ", "true", "TRUE", " yes ", "1", "no", "0", "false", "garbage", "42", " 42 ",
        "\t42", "42\n", "4 2", "+7", "-5", "0x10", "1e3", "99999",
      ],
      field: "reserved_name", of: BuiltInManifests.zrok
    ) { await $0.own(\ZrokFields.reservedName) }
  }

  @Test("A toggle is true only for a loose truthy spelling, and false otherwise")
  func toggle() async throws {
    try await Self.check(
      [
        false, false, false, true, true, true, true, false, false, false, false, false, false,
        false, false, false, false, false, false, false, false,
      ],
      field: "reserve_tunnel", of: BuiltInManifests.zrok
    ) { await $0.own(\ZrokFields.reserveTunnel) }
  }

  @Test("A toggle whose default is on reads false when unset")
  func toggleDefaultingOnStillReadsFalseWhenUnset() async throws {
    // ngrok's inspection switch is declared `.toggle(default: true)` and read as every other
    // flag is, so an unseeded store reads it OFF. Pinned as it is: the seed fills it in on
    // first run, and a read that took the declared default would change what an empty
    // `--set ngrok…disable_inspection=` means.
    try await Self.check(
      [
        false, false, false, true, true, true, true, false, false, false, false, false, false,
        false, false, false, false, false, false, false, false,
      ],
      field: "disable_inspection", of: BuiltInManifests.ngrok
    ) { await $0.own(\NgrokFields.disableInspection) }
  }

  @Test("The MCP send notification is on unless the field says off")
  func notifyOnSend() async throws {
    try await Self.check(
      [
        true, true, true, true, true, true, true, false, false, false, true, true, true, true,
        true, true, true, true, true, true, true,
      ],
      field: "notify_on_send", of: BuiltInManifests.mcp
    ) { await $0.own(\MCPFields.notifyOnSend) }
  }

  @Test("A number trims spaces and tabs, and anything else that is not an integer is nil")
  func syslogPort() async throws {
    try await Self.check(
      [
        nil, nil, nil, nil, nil, nil, 1, nil, 0, nil, nil, 42, 42, 42, nil, nil, 7, -5, nil, nil,
        99999,
      ] as [Int?],
      field: "syslog_port", of: BuiltInManifests.auditLog
    ) { await $0.own(\AuditLogFields.syslogPort) }
  }

  @Test("Retention is the number held to its range, or ninety days")
  func retention() async throws {
    try await Self.check(
      [
        90, 90, 90, 90, 90, 90, 1, 90, 0, 90, 90, 42, 42, 42, 90, 90, 7, 0, 90, 90, 3650,
      ],
      field: "retention_days", of: BuiltInManifests.auditLog
    ) { AuditRetentionPolicy(storedDays: await $0.own(\AuditLogFields.retentionDays)).days }
  }

  @Test("The MCP hourly limit is the number held to its range, or the standard one")
  func sendsPerHour() async throws {
    try await Self.check(
      [
        20, 20, 20, 20, 20, 20, 1, 20, 1, 20, 20, 42, 42, 42, 20, 20, 7, 1, 20, 20, 120,
      ],
      field: "sends_per_hour", of: BuiltInManifests.mcp
    ) { MCPSendLimiter.limit(await $0.own(\MCPFields.sendsPerHour)) }
  }

  @Test("A connection method's select falls back only when it trims to nothing")
  func selectWithFallback() async throws {
    let parts = try await ServiceHostFixture.make()
    let key = TailscaleMethod.manifest.storageKey(for: "exposure")
    let host = await ProxyService<TailscaleMethod>(host: ProxyServiceHost(parts)).proxyHost
    let expected = [
      "tailnet", "tailnet", "tailnet", "true", "TRUE", "yes", "1", "no", "0", "false", "garbage",
      "42", "42", "42", "42\n", "4 2", "+7", "-5", "0x10", "1e3", "99999",
    ]
    for (raw, want) in zip(Self.spellings, expected) {
      if let raw {
        try await parts.settings.set(raw, forKey: key)
      } else {
        try await parts.settings.remove(forKey: key)
      }
      let got = await host.ownOrDefault(\.exposure, "tailnet")
      #expect(got == want, "\(String(reflecting: raw)) read as \(got), expected \(want)")
    }
  }

  @Test("Tailscale's HTTPS port is the integer it trims to, or 443")
  func tailscalePort() async throws {
    let parts = try await ServiceHostFixture.make()
    let key = TailscaleMethod.manifest.storageKey(for: "https_port")
    let host = await ProxyService<TailscaleMethod>(host: ProxyServiceHost(parts)).proxyHost
    let expected = [
      443, 443, 443, 443, 443, 443, 1, 443, 0, 443, 443, 42, 42, 42, 443, 443, 7, -5, 443, 443,
      99999,
    ]
    for (raw, want) in zip(Self.spellings, expected) {
      if let raw {
        try await parts.settings.set(raw, forKey: key)
      } else {
        try await parts.settings.remove(forKey: key)
      }
      let got = await host.own(\.httpsPort) ?? 443
      #expect(got == want, "\(String(reflecting: raw)) read as \(got), expected \(want)")
    }
  }
}
