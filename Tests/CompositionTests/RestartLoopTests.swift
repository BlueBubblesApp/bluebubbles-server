//  RestartLoopTests
//  A published address must not restart the thing that publishes it.
//
//  This pins a live defect, not a hypothetical one. A Cloudflare quick tunnel published
//  `server_address` on connect; `HTTPService` reads that key (`TLSProvisioning` puts it in a
//  generated certificate's SAN) and restarted on it; the five reverse proxies declare a
//  dependency on the HTTP service, so they were restarted with it; the restart reconnected
//  the tunnel; and the reconnect published the address again. Measured on a real machine: the
//  listener was rebuilt and cloudflared respawned about twenty times a second until the
//  process was killed, with 30 MB of log written in ten minutes.
//
//  `ServiceManifest.watchedSettingKeys` already subtracts the keys a service WRITES, and says
//  in its own comment that this is to stop "a restart on each publish". That subtraction only
//  sees a service looping on its own write. Here the writer (a proxy) and the restarter (the
//  HTTP service) are different services, each declaration correct on its own, and the cycle
//  closes through the dependency edge between them.
//
//  See `.claude/docs/architecture.md`.

import BBBuiltIns
import BBHTTPAPI
import BBServiceKit
import BBSettings
import Foundation
import Testing

@testable import BlueBubblesServerCore

@Suite("Restart loops")
struct RestartLoopTests {

  private func httpService() async throws -> HTTPService {
    let context = try await AppContextFixture.make()
    return HTTPService(host: HTTPServiceHost(context, handlers: HandlerRegistry()))
  }

  /// The half that made the loop possible: it IS routed the change.
  ///
  /// Asserted rather than assumed, because "just stop watching it" looks like the simpler
  /// fix and is the wrong one: the key is genuinely read, and a service that reads a
  /// setting it does not watch is the failure `WatchedSettingsTests` exists to catch.
  @Test("The HTTP service still watches the published address, because it reads it")
  func watchesServerAddress() {
    #expect(HTTPService.watchedSettings.contains(Settings.serverAddress.key))
  }

  @Test("A published address alone does not restart the listener")
  func addressAloneDoesNotRestart() async throws {
    let service = try await httpService()
    let action = try await service.apply(
      SettingsChange(changedKeys: [Settings.serverAddress.key])
    )
    #expect(action == .none)
  }

  /// The keys that genuinely rebind or re-authenticate still restart, so the exemption
  /// cannot quietly grow into "this service never restarts".
  @Test(
    "Everything else this service watches still restarts it",
    arguments: [
      Settings.socketPort.key,
      Settings.bindAddress.key,
      Settings.useCustomCertificate.key,
      Settings.password.key,
    ]
  )
  func otherKeysRestart(key: String) async throws {
    let service = try await httpService()
    #expect(try await service.apply(SettingsChange(changedKeys: [key])) == .restart)
  }

  /// A batch carrying both must still restart. Reading "some key I watch is exempt" as
  /// "this change is exempt" would drop a port change that happened to travel with an
  /// address publish.
  @Test("A restart-worthy key traveling with the address still restarts")
  func mixedBatchRestarts() async throws {
    let service = try await httpService()
    let action = try await service.apply(
      SettingsChange(changedKeys: [Settings.serverAddress.key, Settings.socketPort.key])
    )
    #expect(action == .restart)
  }

  /// A key belonging to some OTHER service must not restart this one just by being in the
  /// same batch, which is what a naive `changedKeys.subtracting(exempt)` would do.
  @Test("A key this service does not watch does not restart it")
  func unwatchedKeyDoesNotRestart() async throws {
    let service = try await httpService()
    let action = try await service.apply(
      SettingsChange(changedKeys: [Settings.serverAddress.key, Settings.logLevel.key])
    )
    #expect(action == .none)
  }
}

/// The publish path end to end, as far as the HTTP service: the change a connection method's
/// publish produces names the method as its writer, and it is `HTTPService.liveKeys`, not the
/// writer tag, that keeps it from restarting the listener.
///
/// Asserted because the tag looks as if it should be enough and is not: it keeps a change from
/// the service that WROTE it, and the loop is one hop out, through a different service that
/// reads it. Removing `liveKeys` on the strength of the tag reopens the cloudflared respawn.
@Suite("Restart loops: a published address")
struct PublishedAddressLoopTests {

  @Test("A publish reaches the HTTP service, and does not restart it")
  func publishDoesNotRestartTheListener() async throws {
    let context = try await AppContextFixture.make()
    let changes = await context.settings.changes()
    let scoped = context.scopedSettings(for: CloudflareMethod.manifest)

    #expect(
      await context.serverAddressPublisher.publish("https://tunnel.example", through: scoped))

    var iterator = changes.makeAsyncIterator()
    let change = try #require(await iterator.next())
    #expect(
      change.writer(of: Settings.serverAddress.key)?.rawValue
        == CloudflareMethod.manifest.id.rawValue)

    // What the registry hands the HTTP service: everything, because it did not write it.
    let routed = change.excludingWrites(by: SettingsWriter(HTTPService.manifest.id.rawValue))
    #expect(routed.contains(Settings.serverAddress.key))
    #expect(HTTPService.reloadAction(for: routed) == .none)
  }
}

/// The same loop inside one service: a connection method storing a value in its OWN field.
///
/// zrok saves the token of the share it reserved while it is starting, and `ProxyService`
/// restarts on every change to a field it watches, so the reservation restarted the tunnel it
/// was made for. A field is the method's to write and a person's to edit, so the exemption is
/// by WRITER: a write through the method's own scope names it, and the registry leaves a
/// service's own writes out of what it routes to that service.
@Suite("Restart loops: a connection method's own writes")
struct ProxyOwnWriteRestartTests {

  private let tokenKey = ZrokMethod.manifest.storageKey(for: \ZrokFields.reservedToken)
  private let nameKey = ZrokMethod.manifest.storageKey(for: \ZrokFields.reservedName)
  private let zrok = SettingsWriter(ZrokMethod.manifest.id.rawValue)

  /// The change one write produced, as the registry receives it.
  private func change(
    of parts: ServiceHostFixture, _ write: () async throws -> Void
  ) async throws -> SettingsChange {
    let changes = await parts.settings.changes()
    try await write()
    var iterator = changes.makeAsyncIterator()
    return try #require(await iterator.next())
  }

  @Test("A value the method stored itself is not routed back to it")
  func ownWriteDoesNotRestart() async throws {
    let parts = try await ServiceHostFixture.make()
    let service = ProxyService<ZrokMethod>(host: ProxyServiceHost(parts))
    let change = try await change(of: parts) {
      try await service.proxyHost.setOwn("token-written-by-zrok", field: \.reservedToken)
    }

    #expect(change.writer(of: tokenKey) == zrok)
    let routed = change.excludingWrites(by: zrok)
    #expect(!routed.intersects(ProxyService<ZrokMethod>.watchedSettings))
  }

  @Test("The same field edited by a person restarts it")
  func personEditRestarts() async throws {
    let parts = try await ServiceHostFixture.make()
    let service = ProxyService<ZrokMethod>(host: ProxyServiceHost(parts))
    let change = try await change(of: parts) {
      try await parts.settings.set("token-pasted-by-a-person", forKey: tokenKey, isSecret: false)
    }

    #expect(change.writer(of: tokenKey) == nil)
    #expect(try await service.apply(change.excludingWrites(by: zrok)) == .restart)
  }

  @Test("Another watched field traveling with the method's own write still restarts")
  func mixedBatchRestarts() async throws {
    let service = ProxyService<ZrokMethod>(
      host: ProxyServiceHost(try await ServiceHostFixture.make()))
    let change = SettingsChange(
      changedKeys: [tokenKey, nameKey], writers: [tokenKey: zrok])

    #expect(try await service.apply(change.excludingWrites(by: zrok)) == .restart)
  }

  @Test("A person's edit that a follower reads together with the method's write still restarts")
  func coalescedEditRestarts() async throws {
    // A follower that read late is handed one merged change. If the person edited the field
    // between the method's write and the read, the merged change cannot say whose value is
    // stored, so it is an edit.
    let service = ProxyService<ZrokMethod>(
      host: ProxyServiceHost(try await ServiceHostFixture.make()))
    let merged = SettingsChange(changedKeys: [tokenKey], writtenBy: zrok)
      .merged(with: SettingsChange(changedKeys: [tokenKey]))

    #expect(merged.writer(of: tokenKey) == nil)
    #expect(try await service.apply(merged.excludingWrites(by: zrok)) == .restart)
  }
}
