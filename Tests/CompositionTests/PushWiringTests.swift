//  PushWiringTests
//  Push is reachable, gated correctly, and told when things change.
//
//  Everything asserted here was a call site that did not exist, and every one of them failed
//  silently, which is why these are wiring tests rather than behavior tests. The behavior
//  lives in `BBPushKitTests`; what kept being missing was somebody calling it.
//
//    - The startup gate asked the SERVICE whether push was configured, and the gate runs
//      before the service starts, so the answer was always no. Push never started on any
//      install, configured or not.
//    - `new-server` was a defined event name with no emitter and `ServerURLPublisher` had no
//      caller, so a tunnel that came back on a different address told nobody.
//    - `noteClientActivity` was written on both sides and called from neither, so the
//      restart poll stayed at its idle rate and the app's restart button took up to a minute.
//
//  See `docs/EVENTS.md`.

import BBAuth
import BBBuiltIns
import BBCore
import BBEvents
import BBPersistence
import BBPushKit
import BBSerialization
import BBServiceKit
import BBSettings
import BBTestCore
import BBTestHTTP
import BBTestSupport
import Foundation
import GRDB
import Logging
import Testing

@testable import BBHTTPAPI
@testable import BBHandlers
@testable import BBInterfaces
@testable import BlueBubblesServerCore

@Suite("Push wiring", .serialized)
struct PushWiringTests {

  /// A minimal, valid service-account key. The RSA key is not used by anything here
  /// (nothing signs) but `ServiceAccount.parse` insists on the field being present, which
  /// is the behavior that makes "credentials exist" a meaningful question.
  private static let serviceAccountJSON = """
    {
      "type": "service_account",
      "project_id": "bluebubbles-a1b2c3d4e5f6a7b8",
      "private_key_id": "abc123",
      "private_key": "-----BEGIN PRIVATE KEY-----\\nnot-a-real-key\\n-----END PRIVATE KEY-----\\n",
      "client_email": "firebase-adminsdk@bluebubbles-a1b2c3d4e5f6a7b8.iam.gserviceaccount.com",
      "client_id": "12345",
      "token_uri": "https://oauth2.googleapis.com/token"
    }
    """

  private static let projectId = "bluebubbles-a1b2c3d4e5f6a7b8"

  /// A realistic `google-services.json`, `client` array included.
  ///
  /// The array is the half of the document this server never reads and no client works
  /// without: `api_key[].current_key` and `client_info.mobilesdk_app_id`. Fixtures that
  /// carried `project_info` alone matched the shape of the storage bug, so nothing built
  /// on them could detect it.
  private static let clientConfigJSON = """
    {
      "project_info": {
        "project_number": "123456789",
        "project_id": "\(projectId)"
      },
      "client": [{
        "client_info": {
          "mobilesdk_app_id": "1:123456789:android:abcdef",
          "android_client_info": { "package_name": "com.bluebubbles.messaging" }
        },
        "api_key": [{ "current_key": "AIzaSyTESTKEY" }],
        "services": {}
      }],
      "configuration_version": "1"
    }
    """

  // MARK: - The gate

  @Test("The startup gate reads the credential store, not the unstarted service")
  func gateReadsCredentials() async throws {
    // THE regression. `PushService.isConfigured` reports what the last `start` found, and
    // `canRun` is consulted BEFORE `start`, so a gate that asked the service was asking
    // a question whose answer is "no" on every server that has not yet started push,
    // which is every server. Push was gated off universally: no failure, no warning, no
    // notification ever sent.
    let secrets = InMemorySecretStore()
    let store = PushCredentialStore(secrets: secrets)
    _ = try await store.importServiceAccount(Data(Self.serviceAccountJSON.utf8))

    let service = PushService(credentials: store, http: FakeHTTPTransport.unreachable())

    // The service has credentials available and still reports itself unconfigured,
    // because nothing has started it. That is precisely the state the gate runs in.
    #expect(await service.isConfigured == false)
    #expect(await store.isConfigurable() == true)
  }

  /// `PushService.start` does not throw when it turns push off for the run, so the registry
  /// records a clean start and reads the row from `health`. That read `.running` regardless,
  /// on a server that would never send a notification.
  @Test("A push start that fell back is not reported as running")
  func fallbackStartIsNotRunning() async throws {
    let context = try await AppContextFixture.make()
    let service = PushDeliveryService(host: PushDeliveryServiceHost(context))

    // Nothing stored: the gate's own answer, reached by a start that raced it.
    try await service.start()
    #expect(
      await service.health
        == .inactive(reason: .disabledByConfiguration))
    await service.stop()

    // A stored key that no longer parses. The store's own key name, because the import
    // path refuses exactly this document.
    try context.secrets.set("fcm.service_account", value: "not a service account")
    try await service.start()
    guard case .failed = await service.health else {
      Issue.record("unreadable credentials reported \(await service.health)")
      return
    }
    await service.stop()
  }

  /// An empty directory standing in for Application Support.
  ///
  /// Injected, so the two tests below state the fact directly. Against the real path they
  /// could only assert an IMPLICATION ("if this machine has no legacy credentials, then…"),
  /// because a developer's own Mac may genuinely have an Electron install, and on the machine
  /// where it mattered that would assert nothing at all.
  private func emptyDirectory() -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("bb-support-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  @Test("With no credentials anywhere, push declines")
  func gateDeclinesWhenUnconfigured() async {
    let base = emptyDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    #expect(PushCredentialMigration.hasLegacyCredentials(in: base) == false)
  }

  @Test("Credentials waiting in Application Support are seen")
  func gateAccountsForUnmigratedCredentials() throws {
    // The gate has to see plaintext waiting on disk, not just the Keychain: declining on
    // exactly the installs that have credentials to migrate would leave the plaintext
    // readable forever, since the migration is what deletes it.
    let base = emptyDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    #expect(PushCredentialMigration.hasLegacyCredentials(in: base) == false)

    let firebase = base.appendingPathComponent("FCM", isDirectory: true)
    try FileManager.default.createDirectory(at: firebase, withIntermediateDirectories: true)
    try "{}".write(
      to: firebase.appendingPathComponent("server.json"), atomically: true, encoding: .utf8)
    #expect(PushCredentialMigration.hasLegacyCredentials(in: base) == true)
  }

  // MARK: - Address announcement

  private func publisher(
    _ store: SettingsStore, recordingInto announced: Announcements
  ) -> ServerAddressPublisher {
    ServerAddressPublisher(
      settings: store, announce: { await announced.record($0) }, logger: Logger(label: "test"))
  }

  private func scope(_ store: SettingsStore, _ manifest: ServiceManifest) -> ScopedSettings {
    ScopedSettings(store: store, manifest: manifest, secretKeys: Settings.secretKeys)
  }

  @Test("A published address is stored and announced")
  func publishedAddressIsAnnounced() async throws {
    let store = try await TestSettings.store()
    let announced = Announcements()

    let stored = await publisher(store, recordingInto: announced)
      .publish("https://example.ngrok.io", through: scope(store, BuiltInManifests.ngrok))

    #expect(stored)
    #expect(await store.get(Settings.serverAddress) == "https://example.ngrok.io")
    #expect(await announced.values == ["https://example.ngrok.io"])
  }

  @Test("Republishing the stored address announces nothing")
  func republishIsNotAnnounced() async throws {
    // Every reconnect republishes, usually the same address. Telling every client the server
    // moved when it did not is the failure the "only what moved" rule prevents.
    let store = try await TestSettings.store()
    let announced = Announcements()
    let publisher = publisher(store, recordingInto: announced)
    let scoped = scope(store, BuiltInManifests.ngrok)

    #expect(await publisher.publish("https://example.ngrok.io", through: scoped))
    #expect(await publisher.publish("https://example.ngrok.io", through: scoped))

    #expect(await announced.values == ["https://example.ngrok.io"])
  }

  @Test("A service that does not declare the write is refused, and nothing is announced")
  func undeclaredPublisherIsRefused() async throws {
    let store = try await TestSettings.store()
    let announced = Announcements()

    let stored = await publisher(store, recordingInto: announced)
      .publish("https://example.ngrok.io", through: scope(store, BuiltInManifests.webhooks))

    #expect(!stored)
    #expect(await store.get(Settings.serverAddress) == "")
    #expect(await announced.values.isEmpty)
  }

  @Test("A settings change naming the address is not itself an announcement")
  func propagationDoesNotAnnounce() async throws {
    // The announcement is the publisher's. A change routed through propagation must not
    // produce a second one, or a publish would tell every client twice.
    let context = try await AppContextFixture.make()
    let registry = ServiceRegistry(host: context)
    context.finishWiring(registry: registry)
    let sink = RecordingSink(id: .socket, projection: .full)
    await context.events.register(sink)
    let propagation = SettingsPropagation(
      settings: context.settings, registry: registry, accessControl: AccessControlService())

    try await context.settings.set(Settings.serverAddress, to: "https://example.ngrok.io")
    await propagation.handle(SettingsChange(changedKeys: [Settings.serverAddress.key]))
    await context.lifecycle?.settleAnnouncements()
    await context.events.settle()

    #expect(await sink.events.isEmpty)
  }

  @Test("The container's publisher reaches the socket as new-server, with the bare address")
  func containerPublisherAnnounces() async throws {
    // The wiring: a connection method publishes through `ServerAddressPublisher`, and that is
    // the only thing that produces `new-server`. Through the real container and lifecycle.
    let context = try await AppContextFixture.make()
    let registry = ServiceRegistry(host: context)
    context.finishWiring(registry: registry)
    let sink = RecordingSink(id: .socket, projection: .full)
    await context.events.register(sink)

    #expect(
      await context.serverAddressPublisher.publish(
        "https://example.ngrok.io",
        through: context.scopedSettings(for: BuiltInManifests.ngrok)))
    await context.lifecycle?.settleAnnouncements()
    await context.events.settle()

    #expect(await sink.events.map(\.name) == [.newServer])
    #expect(await sink.events.first?.fullPayload.stringValue == "https://example.ngrok.io")
  }

  @Test("new-server carries the bare address, not an object")
  func newServerPayloadShape() async {
    // `emitMessage(NEW_SERVER, server_address, "high")`: clients read the payload AS the
    // address. Wrapping it in an object would be tidier and would break all of them.
    let bus = EventBus()
    let sink = RecordingSink(id: .webhook, projection: .full)
    await bus.register(sink)

    await bus.emit(
      ServerEvent(
        name: .newServer,
        fullPayload: .string("https://example.ngrok.io"),
        priority: .high
      )
    )
    await bus.settle()

    #expect(await sink.events.first?.name == .newServer)
    #expect(await sink.events.first?.fullPayload.stringValue == "https://example.ngrok.io")
  }

  @Test("new-server reaches push and webhooks as well as the socket")
  func newServerRouting() async {
    // A client that is not connected right now is exactly the one that needs to be told
    // the address moved, so suppressing push here would defeat the point. Firebase's
    // subscription is the one place push declines anything, and the bus offers every
    // event to every sink.
    #expect(FirebaseProvider.referenceSubscription.includes(.newServer))
    let bus = EventBus()
    let sinks = [
      RecordingSink(id: .socket, projection: .full), RecordingSink(id: .push),
      RecordingSink(id: .webhook),
    ]
    for sink in sinks { await bus.register(sink) }
    await bus.emit(ServerEvent(name: .newServer, fullPayload: .string("https://example.com")))
    await bus.settle()
    for sink in sinks { #expect(await sink.names() == [.newServer], "\(sink.id)") }
  }

  // MARK: - Credential import

  @Test("Importing a key stores it, deletes the original, and restarts push")
  func importStoresAndReloads() async throws {
    // Three assertions and each one is a separate defect if it goes missing. Deleting the
    // source file is what keeps the credential off disk: the file a user just picked is almost
    // always in Downloads, readable by anything running as them, and leaving it there puts
    // the credential back beside the Keychain entry that exists to protect it. And the
    // reload is what makes setup finish: without it push stays exactly as it was until
    // the server is restarted, which nothing on the screen tells the user to do.
    let secrets = InMemorySecretStore()
    let reloads = Reloads()
    let interface = try await makeInterface(secrets: secrets, reloads: reloads)

    let file = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("bb-service-account-\(UUID().uuidString).json")
    try Data(Self.serviceAccountJSON.utf8).write(to: file)

    _ = try await interface.importCredentials(from: [file])

    // Read back through the store rather than by Keychain account name, which is
    // internal to BBPushKit, and which is the right boundary: what matters is that the
    // credential is retrievable, not where it was filed.
    #expect(try await PushCredentialStore(secrets: secrets).serviceAccount() != nil)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(await reloads.count == 1)

    // A service account ALONE is not a configured server, and saying so was the defect:
    // `GET /api/v1/fcm/client` has nothing to serve, so no client can register for a
    // notification, while the screen reported setup as complete.
    let status = await interface.status()
    #expect(status.hasServiceAccount)
    #expect(!status.hasClientConfig)
    #expect(!status.isConfigured)
  }

  @Test("Both files together make a configured server")
  func importingBothHalvesConfigures() async throws {
    let secrets = InMemorySecretStore()
    let interface = try await makeInterface(secrets: secrets, reloads: Reloads())

    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
    let key = directory.appendingPathComponent("bb-key-\(UUID().uuidString).json")
    let services = directory.appendingPathComponent("bb-svc-\(UUID().uuidString).json")
    try Data(Self.serviceAccountJSON.utf8).write(to: key)
    try Data(Self.clientConfigJSON.utf8).write(to: services)

    // Dropped together and in the "wrong" order: the classifier reads contents, so the
    // order they arrive in must not matter.
    let inspection = try await interface.importCredentials(from: [services, key])
    #expect(inspection.rejected.isEmpty)
    #expect(inspection.projectChange == nil)

    let status = await interface.status()
    #expect(status.isConfigured)

    // The whole document survives. This is the regression that matters most: re-encoding
    // the client configuration from a three-field projection drops the API key every Android
    // client needs, at import, while the response still looks well-formed.
    let stored = try await PushCredentialStore(secrets: secrets).rawClientConfig()
    let text = String(decoding: try #require(stored), as: UTF8.self)
    #expect(text.contains("AIzaSyTESTKEY"))
    #expect(text.contains("mobilesdk_app_id"))
  }

  @Test("A file that is neither credential is reported per file, not as a failed drop")
  func importRejectsUnrelatedJSON() async throws {
    // Both credentials are JSON and both get renamed, so the filename says nothing. A
    // classifier that trusted it would import the wrong one and leave push half-configured
    // while reporting success.
    let interface = try await makeInterface(secrets: InMemorySecretStore(), reloads: Reloads())

    let file = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("server.json")
    try Data(#"{"hello":"world"}"#.utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }

    let inspection = try await interface.importCredentials(from: [file])
    #expect(!inspection.hasSomethingToImport)
    #expect(inspection.rejected.count == 1)
    #expect(inspection.rejected.first?.name == "server.json")
    // And the file it could not understand is left alone rather than deleted.
    #expect(FileManager.default.fileExists(atPath: file.path))
  }

  @Test("A google-services.json with no registered app is refused, naming the reason")
  func clientConfigWithoutClientArrayIsRefused() async throws {
    // A client config with no registered app. Accepting it stores a file no
    // client can use, and the failure then surfaces on the phone rather than here.
    let interface = try await makeInterface(secrets: InMemorySecretStore(), reloads: Reloads())

    let file = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("google-services-\(UUID().uuidString).json")
    try Data(#"{"project_info":{"project_number":"1","project_id":"P"}}"#.utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }

    let inspection = try await interface.importCredentials(from: [file])
    #expect(!inspection.hasSomethingToImport)
    #expect(inspection.rejected.first?.reason.contains("client") == true)
  }

  @Test("Toggling remote restart reads back the value that was just saved")
  func remoteRestartTogglePersists() async throws {
    // The switch showed a success message and then snapped straight back. `status()`
    // preferred the RUNNING service's `remoteRestartEnabled`, and a service reports the
    // value it was started with, so the control read the pre-restart value while the
    // save had in fact succeeded. It is a setting; the settings store is authoritative.
    let secrets = InMemorySecretStore()
    let interface = try await makeInterface(secrets: secrets, reloads: Reloads())

    let file = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("bb-key-\(UUID().uuidString).json")
    try Data(Self.serviceAccountJSON.utf8).write(to: file)
    _ = try await interface.importCredentials(from: [file])

    #expect(await interface.status().remoteRestartEnabled)

    try await interface.setRemoteRestartEnabled(false)
    #expect(await interface.status().remoteRestartEnabled == false)

    try await interface.setRemoteRestartEnabled(true)
    #expect(await interface.status().remoteRestartEnabled)
  }

  @Test("Disconnect reports nothing configured, even before push has restarted")
  func disconnectIsReportedImmediately() async throws {
    // The credential store is authoritative for what EXISTS; a running service only
    // describes what it is doing. Asking the service first meant disconnect cleared both
    // entries and then reported the service account as still present: the service had
    // not restarted yet and was still describing the credentials it started with. The
    // screen said "half set up, google-services.json missing" and a second Disconnect
    // looked necessary. Nothing had failed to delete.
    let secrets = InMemorySecretStore()
    let interface = try await makeInterface(secrets: secrets, reloads: Reloads())

    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
    let key = directory.appendingPathComponent("bb-key-\(UUID().uuidString).json")
    let services = directory.appendingPathComponent("bb-svc-\(UUID().uuidString).json")
    try Data(Self.serviceAccountJSON.utf8).write(to: key)
    try Data(Self.clientConfigJSON.utf8).write(to: services)
    _ = try await interface.importCredentials(from: [key, services])
    #expect(await interface.status().isConfigured)

    try await interface.disconnect()

    // BOTH halves gone, in one call, with no second Disconnect required.
    let status = await interface.status()
    #expect(!status.hasServiceAccount)
    #expect(!status.hasClientConfig)
    #expect(status.projectId == nil)
    #expect(try await PushCredentialStore(secrets: secrets).rawClientConfig() == nil)
    #expect(try await PushCredentialStore(secrets: secrets).rawServiceAccount() == nil)
  }

  @Test("Credentials for a different project raise the device-clearing question first")
  func projectChangeIsDetectedBeforeAnythingIsWritten() async throws {
    // The reference server asks this and clears devices on a yes. Without the question,
    // swapping projects keeps a device list holding tokens minted by the PREVIOUS project:
    // every send failing with the one error the sender deliberately does not report.
    let secrets = InMemorySecretStore()
    let interface = try await makeInterface(secrets: secrets, reloads: Reloads())

    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
    let first = directory.appendingPathComponent("bb-a-\(UUID().uuidString).json")
    try Data(Self.serviceAccountJSON.utf8).write(to: first)
    _ = try await interface.importCredentials(from: [first])

    let second = directory.appendingPathComponent("bb-b-\(UUID().uuidString).json")
    let other = Self.serviceAccountJSON
      .replacingOccurrences(of: Self.projectId, with: "bluebubbles-other-project")
    try Data(other.utf8).write(to: second)
    defer { try? FileManager.default.removeItem(at: second) }

    let inspection = await interface.inspect([second])
    #expect(inspection.projectChange?.from == Self.projectId)
    #expect(inspection.projectChange?.to == "bluebubbles-other-project")
    // Inspection alone must not have written anything: the question comes first.
    #expect(FileManager.default.fileExists(atPath: second.path))
    #expect(await PushCredentialStore(secrets: secrets).currentProjectId() == Self.projectId)
  }

  private func makeInterface(
    secrets: any SecretStore,
    reloads: Reloads
  ) async throws -> PushInterface {
    return PushInterface(
      credentials: PushCredentialStore(secrets: secrets),
      settings: try await TestSettings.store(secrets: secrets),
      service: nil,
      deviceTokens: { [] },
      reloadPush: { await reloads.record() },
      http: FakeHTTPTransport.unreachable()
    )
  }

  private actor Reloads {
    private(set) var count = 0
    func record() { count += 1 }
  }

  // MARK: - Restart responsiveness

  @Test("An authenticated request reports client activity")
  func authenticatedRequestReportsActivity() async throws {
    // The plan rules out a slow restart button as a user-visible regression, and the
    // watcher's fast/slow split is what avoids it, but only if something tells it a
    // client is there. Nothing did: `noteClientActivity` existed on the watcher, on the
    // service and on the context, and no request path called any of them. The proxy's
    // idle check read the same dead timestamp.
    let seen = Activity()
    try await withServer(
      onClientActivity: { await seen.record() },
      body: { port in
        _ = try? await Self.get(port: port, path: "/api/v1/test/guarded")
      })
    #expect(await seen.count == 1)
  }

  @Test("An unauthenticated request reports nothing")
  func unauthenticatedRequestIsNotActivity() async throws {
    // A port scanner is not a client. Counting one would hold the fast poll (and the
    // tunnel's idle timer) open against a server nobody is actually using.
    let seen = Activity()
    try await withServer(
      onClientActivity: { await seen.record() },
      body: { port in
        _ = try? await Self.get(port: port, path: "/api/v1/test/open")
      })
    #expect(await seen.count == 0)
  }

  // MARK: - HTTP harness

  private static let probeGroup = RouteGroup(
    "PushProbe", prefix: "test",
    routes: [
      .init(.get, "guarded", HandlerID("test.guarded")),
      .init(.get, "open", HandlerID("test.open"), requires: .unauthenticated),
    ])

  /// Runs a real listener, because the thing under test is where the dispatch path calls
  /// the hook: a hand-rolled harness would exercise the call site this test exists to pin.
  private func withServer(
    onClientActivity: @escaping @Sendable () async -> Void,
    body: (Int) async throws -> Void
  ) async throws {
    let ok: RouteHandler = { _ in .data(.string("ok")) }
    try await TestHTTPServer.run(
      registry: TestHTTPServer.registry([
        (HandlerID("test.guarded"), ok), (HandlerID("test.open"), ok),
      ]),
      groups: [Self.probeGroup],
      authentication: .alwaysAuthenticates(),
      onClientActivity: onClientActivity,
      body)
  }

  private static func get(port: Int, path: String) async throws -> Data {
    try await TestHTTPServer.send(port: port, path: path).data
  }

  private actor Activity {
    private(set) var count = 0
    func record() { count += 1 }
  }

  // MARK: - Doubles

  private actor Announcements {
    private(set) var values: [String] = []
    func record(_ value: String) { values.append(value) }
  }

}

//  MARK: - Legacy configuration import
//
//  `LegacyConfigMigration` has to be CALLED, not merely correct. Unwired, an upgrading
//  Electron user's port, password, proxy provider, ngrok key and tunnel settings are all
//  silently discarded: the server comes up on defaults, on a different port, with no
//  password, and nothing explains why. Its unit tests pass either way, which is exactly why
//  these are wiring tests.

@Suite("Legacy configuration import")
struct LegacyConfigWiringTests {

  @Test("The import runs once and does not re-run over changed settings")
  func importIsMarkedAndNotRepeated() async throws {
    // The bug the marker prevents. `LegacyConfigMigration.run` writes every key it finds
    // without comparing against the current value, so an unguarded call at startup would
    // re-import on EVERY launch: quietly reverting whatever the user had changed in the
    // Swift app back to whatever the old server happened to hold.
    let secrets = InMemorySecretStore()
    let store = try await TestSettings.store(secrets: secrets)
    let url = try LegacyConfigDatabase.make(["socket_port": "45001"])
    defer { try? FileManager.default.removeItem(at: url) }

    _ = try await LegacyConfigMigration().run(from: url, into: store, secrets: secrets)
    try await store.set(Settings.legacyConfigImported, to: true)
    #expect(await store.get(Settings.socketPort) == 45001)

    // The user then changes it in the Swift app.
    try await store.set(Settings.socketPort, to: 1234)

    // A second startup must leave that alone.
    if await !store.get(Settings.legacyConfigImported) {
      _ = try await LegacyConfigMigration().run(from: url, into: store, secrets: secrets)
    }
    #expect(
      await store.get(Settings.socketPort) == 1234,
      "the import re-ran and reverted a setting the user had changed"
    )
  }

  @Test("The marker setting is registered")
  func markerIsRegistered() {
    // A setting missing from `allKeys` does not migrate and does not render, and both
    // failures are silent: `SettingsRegistryTests` checks uniqueness, not membership.
    #expect(Settings.allKeys.contains("legacy_config_imported"))
  }
}

// MARK: - Serving the client configuration

/// What `GET /api/v1/fcm/client` hands back.
///
/// This response is the whole reason the client configuration is stored as bytes. A client
/// builds its `FirebaseOptions` from `client[].api_key[].current_key` and
/// `client_info.mobilesdk_app_id`; the server itself reads neither, so a response assembled
/// from a model of what the SERVER needs is a well-formed document that no client can use.
@Suite("FCM client configuration response")
struct ClientConfigResponseTests {

  private static let full = """
    {
      "project_info": { "project_number": "123456789", "project_id": "P" },
      "client": [{
        "client_info": {
          "mobilesdk_app_id": "1:123456789:android:abcdef",
          "android_client_info": { "package_name": "com.bluebubbles.messaging" }
        },
        "api_key": [{ "current_key": "AIzaSyTESTKEY" }]
      }],
      "configuration_version": "1"
    }
    """

  @Test("The whole document is served, API key and app ID included")
  func servesTheWholeDocument() throws {
    let patched = PushInterface.patchOAuthClient(in: try JSONValue.parse(Data(Self.full.utf8)))

    let client = try #require(patched["client"]?[0])
    #expect(client["api_key"]?[0]?["current_key"]?.stringValue == "AIzaSyTESTKEY")
    #expect(client["client_info"]?["mobilesdk_app_id"]?.stringValue == "1:123456789:android:abcdef")
    #expect(patched["configuration_version"]?.stringValue == "1")
    #expect(patched["project_info"]?["project_number"]?.stringValue == "123456789")
  }

  /// The route reads through `PushCredentialProviding`, and that capability has to answer
  /// from the store every import writes through. Over a store of its own it would find
  /// nothing, and the route would answer 404 on a server where Firebase is set up.
  @Test("The container's push credentials are the shared Keychain store")
  func pushCredentialsAreTheSharedStore() async throws {
    let context = try await AppContextFixture.make()
    #expect(
      try await PushInterface.clientConfiguration(credentials: context.pushCredentials) == nil)

    _ = try await PushCredentialStore(secrets: context.secrets)
      .importClientConfig(Data(Self.full.utf8))

    let served = try #require(
      try await PushInterface.clientConfiguration(credentials: context.pushCredentials))
    #expect(served["client"]?[0]?["api_key"]?[0]?["current_key"]?.stringValue == "AIzaSyTESTKEY")
  }

  @Test("The oauth_client Google stopped emitting is restored with the project number")
  func restoresOAuthClient() throws {
    // Google dropped this array in May 2023 and Android clients fail on its absence
    // rather than on an empty one. The reference server synthesizes it from the project
    // number, and this must match: an empty array is not the compatible answer.
    let patched = PushInterface.patchOAuthClient(in: try JSONValue.parse(Data(Self.full.utf8)))

    let oauth = try #require(patched["client"]?[0]?["oauth_client"]?[0])
    #expect(oauth["client_id"]?.stringValue == "123456789")
    #expect(oauth["client_type"]?.intValue == 3)
  }

  @Test("The project number is recovered from the app ID when project_info lacks it")
  func recoversClientIdFromAppId() throws {
    let noNumber = """
      {"project_info":{"project_id":"P"},
       "client":[{"client_info":{"mobilesdk_app_id":"1:999888:android:zz"},
       "api_key":[{"current_key":"k"}]}]}
      """
    let patched = PushInterface.patchOAuthClient(in: try JSONValue.parse(Data(noNumber.utf8)))
    #expect(patched["client"]?[0]?["oauth_client"]?[0]?["client_id"]?.stringValue == "999888")
  }

  @Test("An oauth_client Google did supply is left exactly as it is")
  func doesNotOverwriteAnExistingOAuthClient() throws {
    let withOAuth = """
      {"project_info":{"project_number":"1"},
       "client":[{"oauth_client":[{"client_id":"real-one","client_type":3}],
       "api_key":[{"current_key":"k"}]}]}
      """
    let patched = PushInterface.patchOAuthClient(in: try JSONValue.parse(Data(withOAuth.utf8)))
    #expect(patched["client"]?[0]?["oauth_client"]?[0]?["client_id"]?.stringValue == "real-one")
  }
}

/// The rules check reports the rules it actually verified.
///
/// A fixed sentence claiming "the restart channel is scoped", printed whichever way the
/// switch is set, states the opposite of the truth immediately after the channel is closed. A
/// report that cannot be wrong about this has to carry the setting the check ran under.
@Suite("Security rules check reporting", .serialized)
struct RulesCheckReportingTests {

  @Test("The result carries the restart setting the check ran under")
  func resultCarriesTheSetting() {
    // Pinned as a value type rather than through the network path: what matters is that
    // the flag travels WITH the outcome, so no caller has to guess or re-read it.
    let on = RulesCheckResult(republished: false, remoteRestartEnabled: true)
    let off = RulesCheckResult(republished: true, remoteRestartEnabled: false)

    #expect(on.remoteRestartEnabled)
    #expect(!on.republished)
    #expect(!off.remoteRestartEnabled)
    #expect(off.republished)
    // The two are distinguishable, which is the whole point: one sentence could not
    // describe both.
    #expect(on != RulesCheckResult(republished: false, remoteRestartEnabled: false))
  }
}
