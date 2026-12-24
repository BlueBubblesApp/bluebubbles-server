//  CloudflareRefusalTests
//  A Cloudflare mode missing what it needs declines to start and names what is missing.
//
//  Each refusal is a notice a person acts on, keyed so publishing an address withdraws it, and
//  each comes before cloudflared is ever launched: a named tunnel with no hostname would have
//  no address to publish, and a configuration file that cannot be read would otherwise be
//  swapped for a quick tunnel nobody asked for.

import BBBuiltIns
import BBCore
import BBDiagnostics
import BBProxy
import BBServiceKit
import BBTestCore
import BBTooling
import Foundation
import Testing

@testable import BlueBubblesServerCore

@Suite("Cloudflare refusals")
struct CloudflareRefusalTests {

  /// A host whose cloudflared resolves, so only the mode's own checks can refuse.
  private func host() async throws -> (ProxyHost<CloudflareFields>, ServiceHostFixture) {
    let parts = try await ServiceHostFixture.make()
    let tools = ToolManager(
      store: ToolStore(
        root: FileManager.default.temporaryDirectory
          .appendingPathComponent("bb-cloudflare-tools-\(UUID().uuidString)", isDirectory: true)
      ),
      transport: FakeHTTPTransport.unreachable(),
      bundledLocator: { _ in "/usr/bin/true" },
      discovery: ToolDiscovery(prefixes: []))
    await tools.register([CloudflareMethod.manifest])
    let host = ProxyHost<CloudflareFields>(
      scoped: parts.scopes.scopedSettings(for: CloudflareMethod.manifest),
      alerts: parts.alerts, logger: parts.logger, tools: tools,
      daemonLedger: parts.daemonLedger, manifest: CloudflareMethod.manifest)
    return (host, parts)
  }

  private func notice(
    after host: ProxyHost<CloudflareFields>, in parts: ServiceHostFixture
  ) async -> (title: String, body: String, key: String)? {
    _ = await CloudflareMethod.makeProvider(host)
    let prefix = ProxyAttentionAlerts.everyAlertPrefix(for: CloudflareMethod.manifest.id)
    let raised = await parts.alerts.all().filter {
      $0.dedupeKey?.rawValue.hasPrefix(prefix.rawValue) == true
    }
    guard raised.count == 1, let alert = raised.first, let key = alert.dedupeKey else {
      return nil
    }
    return (alert.title, alert.body, key.rawValue)
  }

  private func key(_ refusal: String) -> String {
    ProxyAttentionAlerts.Key.refusal(refusal).dedupeKey(for: CloudflareMethod.manifest.id)
      .rawValue
  }

  @Test("A named tunnel with no hostname is refused before its token is asked for")
  func hostnameMissing() async throws {
    let (host, parts) = try await host()
    try await host.setOwn(CloudflareOptions.Mode.token.rawValue, field: \.mode)

    let notice = try #require(await notice(after: host, in: parts))
    #expect(notice.title == "Cloudflare needs the hostname your tunnel uses")
    #expect(notice.key == key("hostname-missing"))
  }

  @Test("A token tunnel with no token is refused")
  func tokenMissing() async throws {
    let (host, parts) = try await host()
    try await host.setOwn(CloudflareOptions.Mode.token.rawValue, field: \.mode)
    try await host.setOwn("bb.example.com", field: \.hostname)

    let notice = try #require(await notice(after: host, in: parts))
    #expect(notice.title == "Cloudflare has no tunnel token")
    #expect(notice.key == key("token-missing"))
  }

  @Test("A configuration tunnel with no file chosen asks for one")
  func configurationNotChosen() async throws {
    let (host, parts) = try await host()
    try await host.setOwn(CloudflareOptions.Mode.configuration.rawValue, field: \.mode)
    try await host.setOwn("bb.example.com", field: \.hostname)

    let notice = try #require(await notice(after: host, in: parts))
    #expect(notice.title == "The Cloudflare configuration file cannot be read")
    #expect(notice.body.hasPrefix("Choose the `config.yml`"))
    #expect(notice.key == key("config-unreadable"))
  }

  @Test("A configuration file that is gone is named, not replaced by a quick tunnel")
  func configurationUnreadable() async throws {
    let (host, parts) = try await host()
    let missing = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-missing-\(UUID().uuidString).yml").path
    try await host.setOwn(CloudflareOptions.Mode.configuration.rawValue, field: \.mode)
    try await host.setOwn("bb.example.com", field: \.hostname)
    try await host.setOwn(missing, field: \.configFile)

    let notice = try #require(await notice(after: host, in: parts))
    #expect(notice.title == "The Cloudflare configuration file cannot be read")
    #expect(notice.body.hasPrefix("This server cannot read \(missing)."))
    #expect(notice.key == key("config-unreadable"))
  }
}
