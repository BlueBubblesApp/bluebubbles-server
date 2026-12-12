//  ProxyStartRetryTests
//  A connection method that cannot start is retried when its provider failed, and is not
//  when a person has to act.
//
//  The two need opposite answers. A missing token or binary is fixed by an edit, which
//  restarts the service on its own, so retrying only re-raises the same notice. An outage on
//  the provider's end is fixed by nothing on this Mac, so the method has to keep trying until
//  the provider comes back. Retried by nothing but a network change for a decline, and by the
//  registry's budget for a throw, which ends after about eleven minutes, an outage at the
//  wrong moment leaves the server unreachable until somebody restarts it.
//
//  The methods here are scripted: each attempt takes the next step, and the last step repeats.
//  Every wait between attempts is on a `TestClock`, which `step` moves past the next one.

import BBBuiltIns
import BBCore
import BBDiagnostics
import BBProxy
import BBServiceKit
import BBSettings
import BBSystem
import BBTestCore
import BBTestSupport
import Foundation
import Testing

@testable import BlueBubblesServerCore

private actor Script {
  enum Step { case unavailable, needsPerson, connects, connectFails }

  private var steps: [Step]
  private(set) var attempts = 0

  init(_ steps: [Step]) { self.steps = steps }

  func next() -> Step {
    attempts += 1
    return steps.count > 1 ? steps.removeFirst() : steps[0]
  }
}

private actor ConnectingProvider: ProxyProviding {
  nonisolated let identifier = ServiceIdentifier("app.test.proxy.connecting")
  private(set) var currentAddress: String?
  func connect() async throws -> String {
    currentAddress = "https://example.test"
    return "https://example.test"
  }
  func disconnect() async { currentAddress = nil }
}

private actor UnreachableProvider: ProxyProviding {
  nonisolated let identifier = ServiceIdentifier("app.test.proxy.unreachable")
  let currentAddress: String? = nil
  func connect() async throws -> String {
    throw ProxyError.tunnelFailed(reason: "the provider could not be reached")
  }
  func disconnect() async {}
}

/// Two fast waits, then a steady one. The durations only matter to the test clock.
private let quickPace = ProxyRetryPace(
  fast: [.seconds(1), .seconds(2)], steady: .seconds(3))

private protocol ScriptedMethod: ProxyMethod where Fields == ZrokFields {
  static var script: Script { get }
}

extension ScriptedMethod {
  static var manifest: ServiceManifest { BuiltInManifests.zrok }
  static var retryPace: ProxyRetryPace { quickPace }

  static func makeProvider(_ host: ProxyHost<Fields>) async -> ProxyStart {
    switch await script.next() {
    case .unavailable:
      host.providerUnavailable("the provider is down", detail: "The provider is down.")
    case .needsPerson:
      await host.needsAttention(title: "a token is missing", body: "Paste one.", key: "token")
    case .connects: .ready(ConnectingProvider())
    case .connectFails: .ready(UnreachableProvider())
    }
  }
}

private enum RecoveringMethod: ScriptedMethod {
  static let script = Script([.unavailable, .unavailable, .connects])
}
private enum MisconfiguredMethod: ScriptedMethod {
  static let script = Script([.needsPerson])
}
private enum UnreachableMethod: ScriptedMethod {
  static let script = Script([.connectFails, .connects])
}
private enum DownMethod: ScriptedMethod {
  static let script = Script([.unavailable])
}
private enum StoppedMethod: ScriptedMethod {
  static let script = Script([.unavailable])
}
private enum LongOutageMethod: ScriptedMethod {
  static let script = Script([.unavailable])
}
private enum OutageThenRecoveryMethod: ScriptedMethod {
  static let script = Script(Array(repeating: .unavailable, count: 6) + [.connects])
}
private enum FixedThenConnectsMethod: ScriptedMethod {
  static let script = Script([.needsPerson, .connects])
}
private enum RefusedThenStoppedMethod: ScriptedMethod {
  static let script = Script([.needsPerson])
}

@Suite("Connection method start retries")
struct ProxyStartRetryTests {

  static let typedDedupeKeys = PolicyRule(
    rule: "A connection method never spells an alert's dedupe key by hand: a literal falls "
      + "outside `everyAlertPrefix`, and nothing withdraws its notice.",
    fix: "Use a `ProxyAttentionAlerts.Key`.",
    home: "Sources/BlueBubblesServerCore/CLAUDE.md, "
      + #""Every key a connection method raises comes from `ProxyAttentionAlerts.Key`""#)

  private static let gaveUpKey = ProxyAttentionAlerts.Key.gaveUp.dedupeKey(
    for: BuiltInManifests.zrok.id)

  /// A service on a test clock, so the waits between attempts move only when `step` says.
  private func service<Method: ProxyMethod>(
    _ method: Method.Type
  ) async throws -> (ProxyService<Method>, TestClock, ServiceHostFixture) {
    let parts = try await ServiceHostFixture.make()
    let clock = TestClock()
    return (ProxyService<Method>(host: ProxyServiceHost(parts), clock: clock), clock, parts)
  }

  /// Waits for the method to reach its next wait, then moves past it.
  private func step(_ clock: TestClock) async throws {
    try await clock.waitForSleepers(1)
    clock.advance(by: .seconds(1000))
  }

  @Test("A provider outage is retried until the provider comes back")
  func outageRecovers() async throws {
    let (service, clock, _) = try await service(RecoveringMethod.self)
    try await service.start()
    try await step(clock)
    try await step(clock)

    try await waitUntil("the method running") { await service.health == .running }
    #expect(await RecoveringMethod.script.attempts == 3)
    #expect(clock.waits == [.seconds(1), .seconds(2)])
    await service.stop()
  }

  @Test("A provider outage reports failed, with the provider's reason")
  func outageIsFailed() async throws {
    let (service, _, _) = try await service(DownMethod.self)
    try await service.start()

    #expect(await service.health == .failed(reason: "the provider is down"))
    await service.stop()
  }

  @Test("Something only a person can fix is reported as waiting on them, and not retried")
  func misconfigurationIsNotRetried() async throws {
    let (service, clock, _) = try await service(MisconfiguredMethod.self)
    try await service.start()

    #expect(await service.health == .waiting(reason: "a token is missing", on: .person))
    // Nothing is waiting to try again, so nothing ever will.
    #expect(clock.sleeperCount == 0)
    #expect(clock.waits.isEmpty)
    #expect(await MisconfiguredMethod.script.attempts == 1)
    await service.stop()
  }

  @Test("A tunnel that cannot connect is retried rather than thrown to the registry")
  func connectFailureIsRetried() async throws {
    let (service, clock, _) = try await service(UnreachableMethod.self)
    try await service.start()
    #expect(await service.health == .failed(reason: "could not connect"))
    try await step(clock)

    try await waitUntil("the method running") { await service.health == .running }
    #expect(await UnreachableMethod.script.attempts == 2)
    await service.stop()
  }

  @Test("Stopping the service ends its retries")
  func stopEndsRetries() async throws {
    let (service, clock, _) = try await service(StoppedMethod.self)
    try await service.start()
    try await clock.waitForSleepers(1)
    await service.stop()

    let attempts = await StoppedMethod.script.attempts
    clock.advance(by: .seconds(1000))
    #expect(clock.sleeperCount == 0)
    #expect(await StoppedMethod.script.attempts == attempts)
    #expect(await service.health == .failed(reason: .notConnected))
  }

  @Test("An outage that outlasts the fast retries is raised once, and keeps being retried")
  func longOutageIsRaised() async throws {
    let (service, clock, parts) = try await service(LongOutageMethod.self)
    try await service.start()
    // The start and the two fast retries fail; the one after them is told.
    try await step(clock)
    try await step(clock)
    try await waitUntil("the gave-up notice") {
      await parts.alerts.all().contains { $0.dedupeKey == Self.gaveUpKey }
    }
    let attemptsAtNotice = await LongOutageMethod.script.attempts
    #expect(attemptsAtNotice == 3)
    for _ in 0..<3 { try await step(clock) }
    try await clock.waitForSleepers(1)

    #expect(await LongOutageMethod.script.attempts == attemptsAtNotice + 3)
    #expect(await parts.alerts.all().filter { $0.dedupeKey == Self.gaveUpKey }.count == 1)
    #expect(clock.waits.suffix(4) == Array(repeating: .seconds(3), count: 4))
    await service.stop()
  }

  @Test("The notice is withdrawn when the provider comes back")
  func recoveryWithdrawsTheNotice() async throws {
    let (service, clock, parts) = try await service(OutageThenRecoveryMethod.self)
    try await service.start()
    for _ in 0..<6 { try await step(clock) }

    try await waitUntil("the method running") { await service.health == .running }
    #expect(await OutageThenRecoveryMethod.script.attempts == 7)
    #expect(await !parts.alerts.all().contains { $0.dedupeKey == Self.gaveUpKey })
    await service.stop()
  }

  // MARK: - Every notice is withdrawn

  /// One notice of every kind a method raises, so a kind the withdrawal misses is named.
  private static let everyKind: [ProxyAttentionAlerts.Key] = [
    .refusal("token"), .step("sign-in"), .toolMissing, .gaveUp, .addressNotSaved,
  ]

  private func raiseEveryKind(on alerts: AlertCenter) async {
    for key in Self.everyKind {
      await alerts.raise(
        UserAlert(
          severity: .warning, title: "\(key)", body: "", source: Subsystem(rawValue: "test"),
          dedupeKey: key.dedupeKey(for: BuiltInManifests.zrok.id)))
    }
  }

  private func zrokNotices(in alerts: AlertCenter) async -> [String] {
    let prefix = ProxyAttentionAlerts.everyAlertPrefix(for: BuiltInManifests.zrok.id)
    return await alerts.all().compactMap(\.dedupeKey).filter { $0.hasPrefix(prefix) }
      .map(\.rawValue)
  }

  /// "ngrok has no auth token" stayed up after the tunnel connected: the address withdrew
  /// the provider's steps and the gave-up notice, and nothing else.
  @Test("Publishing an address withdraws every notice the method raised")
  func addressWithdrawsEveryNotice() async throws {
    let parts = try await ServiceHostFixture.make()
    let service = ProxyService<FixedThenConnectsMethod>(host: ProxyServiceHost(parts))
    try await service.start()
    #expect(await service.health == .waiting(reason: "a token is missing", on: .person))
    await raiseEveryKind(on: parts.alerts)
    #expect(await zrokNotices(in: parts.alerts).count == Self.everyKind.count)

    // The edit that supplies the token, as the start it brings.
    try await service.start()

    #expect(await service.health == .running)
    #expect(await zrokNotices(in: parts.alerts).isEmpty)
    await service.stop()
  }

  @Test("Stopping withdraws every notice the method raised")
  func stopWithdrawsEveryNotice() async throws {
    let parts = try await ServiceHostFixture.make()
    let service = ProxyService<RefusedThenStoppedMethod>(host: ProxyServiceHost(parts))
    try await service.start()
    await raiseEveryKind(on: parts.alerts)

    await service.stop()

    #expect(await zrokNotices(in: parts.alerts).isEmpty)
  }

  @Test("Every key shares its method's prefix, and no other method's")
  func keysShareOnePrefix() {
    let method = ServiceIdentifier("app.test.proxy.tunnel")
    // An identifier that EXTENDS the first, which a `.`-separated prefix would match.
    let longer = ServiceIdentifier("app.test.proxy.tunnel.edge")
    let prefix = ProxyAttentionAlerts.everyAlertPrefix(for: method)
    for key in Self.everyKind {
      #expect(key.dedupeKey(for: method).hasPrefix(prefix))
      #expect(!key.dedupeKey(for: longer).hasPrefix(prefix))
    }
    #expect(
      ProxyAttentionAlerts.Key.step("x").dedupeKey(for: method)
        .hasPrefix(ProxyAttentionAlerts.dedupeKeyPrefix(for: method)))
  }

  /// The rule the two tests above depend on, for a raise site added later: a key spelled as
  /// a literal falls outside `everyAlertPrefix`, and nothing withdraws its notice.
  @Test("No connection method spells a dedupe key by hand")
  func noLiteralDedupeKeys() throws {
    let files = try SourceScanner.swiftFiles(
      under: "Sources/BlueBubblesServerCore/Composition/Services/Proxy", minimum: 6)
    let offenses = SourceScanner.offenses(in: files) { _, line in
      line.code.contains("dedupeKey: \"") || line.code.contains("dedupeKeyPrefix: \"")
    }
    #expect(offenses.isEmpty, Self.typedDedupeKeys.comment(offenses))
  }

  // MARK: - A missing program

  /// Writes a program the tool manager will accept as the user's own copy.
  private func stubProgram() throws -> String {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-proxy-tool-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let path = directory.appendingPathComponent("zrok").path
    try "#!/bin/sh\necho stub\n".write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
  }

  @Test("A missing program starts the method when it arrives, with no edit and no restart")
  func toolArrivalStartsTheMethod() async throws {
    let parts = try await ServiceHostFixture.make()
    await parts.tools.register([BuiltInManifests.zrok])
    let service = ProxyService<NeedsProgramMethod>(host: ProxyServiceHost(parts))
    try await service.start()
    #expect(await service.health == .waiting(reason: "zrok is not installed", on: .person))
    let missingKey = ProxyAttentionAlerts.Key.toolMissing.dedupeKey(for: BuiltInManifests.zrok.id)
    #expect(await parts.alerts.all().contains { $0.dedupeKey == missingKey })

    try await parts.tools.adoptExternalBinary(
      at: try stubProgram(), for: "zrok", allowUnknownVersion: true)

    try await waitUntil("the method running") { await service.health == .running }
    #expect(await !parts.alerts.all().contains { $0.dedupeKey == missingKey })
    await service.stop()
  }

  @Test("A refusal a program does not answer is not retried when one arrives")
  func unrelatedToolEventIsIgnored() async throws {
    let parts = try await ServiceHostFixture.make()
    await parts.tools.register([BuiltInManifests.zrok])
    let service = ProxyService<TokenlessMethod>(host: ProxyServiceHost(parts))
    try await service.start()

    try await parts.tools.adoptExternalBinary(
      at: try stubProgram(), for: "zrok", allowUnknownVersion: true)
    try await Task.sleep(for: .milliseconds(50))

    #expect(await TokenlessMethod.script.attempts == 1)
    await service.stop()
  }

  // MARK: - A program replaced while running

  /// A running method on the user's own copy of zrok, and the record of what it was built with.
  private func runningOn<Method: RecordingProgramMethod>(
    _ method: Method.Type
  ) async throws -> (ServiceHostFixture, ProxyService<Method>, String) {
    let parts = try await ServiceHostFixture.make()
    await parts.tools.register([BuiltInManifests.zrok])
    let first = try stubProgram()
    try await parts.tools.adoptExternalBinary(at: first, for: "zrok", allowUnknownVersion: true)
    let service = ProxyService<Method>(host: ProxyServiceHost(parts))
    try await service.start()
    #expect(await service.health == .running)
    #expect(await Method.built.paths == [first])
    return (parts, service, first)
  }

  @Test("Replacing the program a running method uses restarts it on the new one")
  func replacedProgramRestarts() async throws {
    let (parts, service, first) = try await runningOn(UpdatedProgramMethod.self)

    let second = try stubProgram()
    try await parts.tools.adoptExternalBinary(at: second, for: "zrok", allowUnknownVersion: true)

    try await waitUntil("a restart on the replaced program") {
      await UpdatedProgramMethod.built.paths == [first, second]
    }
    try await waitUntil("the method running") { await service.health == .running }
    await service.stop()
  }

  /// The service handles tool events one at a time, in order. So "this event did nothing" is
  /// proved by a second event that does something: once its restart is seen, the first has
  /// been handled, and any restart it caused would already be on the record.
  private func replaceProgram(
    in parts: ServiceHostFixture, until built: @escaping @Sendable () async -> [String]
  ) async throws -> String {
    let sentinel = try stubProgram()
    try await parts.tools.adoptExternalBinary(
      at: sentinel, for: "zrok", allowUnknownVersion: true)
    try await waitUntil("the restart on the replaced program") {
      await built().last == sentinel
    }
    return sentinel
  }

  @Test("A tool event that leaves the program as it was restarts nothing")
  func unchangedProgramDoesNotRestart() async throws {
    let (parts, service, first) = try await runningOn(UnchangedProgramMethod.self)

    // Rewrites the preference it already has: a status is published, and nothing a running
    // method uses has changed. Asserted to have been published, or this would pass by
    // having tested nothing.
    let updates = await parts.tools.stream()
    try await parts.tools.setPreference(.automatic, for: "zrok")
    var iterator = updates.makeAsyncIterator()
    #expect(await iterator.next()?.id == "zrok")

    let sentinel = try await replaceProgram(in: parts) {
      await UnchangedProgramMethod.built.paths
    }
    #expect(await UnchangedProgramMethod.built.paths == [first, sentinel])
    await service.stop()
  }

  @Test("A program that goes away leaves the running tunnel alone")
  func removedProgramKeepsRunning() async throws {
    let (parts, service, first) = try await runningOn(RemovedProgramMethod.self)

    try await parts.tools.clearExternalBinary(for: "zrok")

    let sentinel = try await replaceProgram(in: parts) {
      await RemovedProgramMethod.built.paths
    }
    // One restart, the sentinel's: the removal before it restarted nothing.
    #expect(await RemovedProgramMethod.built.paths == [first, sentinel])
    await service.stop()
  }

  // MARK: - The network moving

  @Test("A LAN address that moves with the network is republished")
  func lanAddressFollowsTheNetwork() async throws {
    let parts = try await ServiceHostFixture.make()
    let service = ProxyService<MovingLANMethod>(host: ProxyServiceHost(parts))
    try await service.start()
    #expect(await service.supervisor.address == "http://192.0.2.10:1234")

    MovingLANMethod.resolver.set("192.0.2.20")
    await service.networkSettled(.becameUnavailable(Self.path(satisfied: false)))
    #expect(await service.supervisor.address == "http://192.0.2.10:1234")

    await service.networkSettled(.changed(Self.path(satisfied: true)))
    #expect(await service.supervisor.address == "http://192.0.2.20:1234")
    #expect(await parts.settings.get(Settings.serverAddress) == "http://192.0.2.20:1234")
    await service.stop()
  }

  private static func path(satisfied: Bool) -> NetworkPath {
    NetworkPath(isSatisfied: satisfied, interfaces: ["en0"], localAddresses: [])
  }
}

/// Needs its program, and starts once the tool manager has one.
private enum NeedsProgramMethod: ProxyMethod {
  static var manifest: ServiceManifest { BuiltInManifests.zrok }
  typealias Fields = ZrokFields

  static func makeProvider(_ host: ProxyHost<Fields>) async -> ProxyStart {
    guard await host.toolExecutable() != nil else { return await host.toolMissing() }
    return .ready(ConnectingProvider())
  }
}

/// Records which program each provider was built with.
private actor BuiltWith {
  private(set) var paths: [String] = []
  func record(_ path: String) { paths.append(path) }
}

/// Needs its program, and remembers every program it was built with.
private protocol RecordingProgramMethod: ProxyMethod where Fields == ZrokFields {
  static var built: BuiltWith { get }
}

extension RecordingProgramMethod {
  static var manifest: ServiceManifest { BuiltInManifests.zrok }

  static func makeProvider(_ host: ProxyHost<Fields>) async -> ProxyStart {
    guard let path = await host.toolExecutable() else { return await host.toolMissing() }
    await built.record(path)
    return .ready(ConnectingProvider())
  }
}

private enum UpdatedProgramMethod: RecordingProgramMethod {
  static let built = BuiltWith()
}
private enum UnchangedProgramMethod: RecordingProgramMethod {
  static let built = BuiltWith()
}
private enum RemovedProgramMethod: RecordingProgramMethod {
  static let built = BuiltWith()
}

/// Refused for a token, which no program arriving can answer.
private enum TokenlessMethod: ScriptedMethod {
  static let script = Script([.needsPerson])
}

/// A LAN provider whose resolver the test moves, as a new lease would.
private enum MovingLANMethod: ProxyMethod {
  final class Resolver: Sendable {
    private let current = Locked<String?>("192.0.2.10")
    func set(_ address: String?) { current.withLock { $0 = address } }
    func resolve() -> String? { current.withLock { $0 } }
  }

  static let resolver = Resolver()
  static var manifest: ServiceManifest { BuiltInManifests.lan }
  typealias Fields = LANFields

  static func makeProvider(_ host: ProxyHost<Fields>) async -> ProxyStart {
    .ready(
      LANProxy(
        identifier: host.manifest.id, port: 1234, addressResolver: { resolver.resolve() }))
  }
}
