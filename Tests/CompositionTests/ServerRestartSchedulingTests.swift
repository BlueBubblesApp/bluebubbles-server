//  ServerRestartSchedulingTests
//  A whole-server restart is serialized with the server's stop, and a request that joins a
//  pending restart is honored rather than dropped.
//
//  Both restart routes answer 200 before the restart begins, so a client cannot tell a
//  restart that ran from one that was dropped. Two ways it went wrong: a `.process` request
//  arriving while a `.services` restart was pending joined it and was never performed, and a
//  restart already scheduled when the server stopped ran its `startAll` after the stop's
//  `stopAll`, bringing every service back on a stopped server.
//
//  The process replacement is faked throughout: the real one ends the process running it.

import BBBuiltIns
import BBHTTPAPI
import BBServiceKit
import BBTestSupport
import Foundation
import Logging
import Testing

@testable import BlueBubblesServerCore

/// What the service and the faked process replacement did, in order.
private actor RestartProbe {
  private(set) var log: [String] = []
  /// While closed, a start waits here, so a test can hold a restart part-way through.
  private var gate: CheckedContinuation<Void, Never>?
  private var holdsStarts = false

  func note(_ entry: String) { log.append(entry) }

  func holdNextStart() { holdsStarts = true }

  func enterStart() async {
    log.append("start")
    guard holdsStarts else { return }
    holdsStarts = false
    await withCheckedContinuation { gate = $0 }
  }

  var isHolding: Bool { gate != nil }

  func release() {
    gate?.resume()
    gate = nil
  }
}

private struct ProbeHost: Sendable {
  let probe: RestartProbe
}

private actor RecordedService: Service {
  static var manifest: ServiceManifest { .minimal(id: "test.recorded") }
  private let probe: RestartProbe
  init(host: ProbeHost) { probe = host.probe }

  func start() async { await probe.enterStart() }
  func stop() async { await probe.note("stop") }
  var health: ServiceHealth { get async { .running } }
}

@Suite("Server restart scheduling")
struct ServerRestartSchedulingTests {

  /// A lifecycle over a real registry holding one recorded service. The registry is returned
  /// because the lifecycle holds it unowned.
  private func lifecycle(
    _ probe: RestartProbe
  ) async throws -> (ServerLifecycle, ServiceRegistry<AppContext>) {
    let context = try await AppContextFixture.make()
    let registry = ServiceRegistry<AppContext>(host: context)
    await registry.register(RecordedService.self) { _ in ProbeHost(probe: probe) }
    let lifecycle = ServerLifecycle(
      registry: registry,
      events: context.events,
      pushDelivery: { nil },
      logger: Logger(label: "bluebubbles.test"),
      processReplacement: { await probe.note("process") }
    )
    return (lifecycle, registry)
  }

  @Test("A process restart asked for behind a pending services restart replaces it")
  func processUpgradesAPendingServicesRestart() async throws {
    let probe = RestartProbe()
    let (lifecycle, registry) = try await lifecycle(probe)

    await lifecycle.schedule(.services, after: .milliseconds(100))
    await lifecycle.schedule(.process, after: .zero)

    try await waitUntil("the process restart") { await probe.log.contains("process") }
    // Upgraded before it began, so the services restart never ran on its own: the process
    // restart stops every service itself.
    #expect(await probe.log == ["process"])
    await lifecycle.stop()
    withExtendedLifetime(registry) {}
  }

  @Test("A process restart asked for during a services restart runs after it")
  func processRunsAfterAServicesRestartInFlight() async throws {
    let probe = RestartProbe()
    let (lifecycle, registry) = try await lifecycle(probe)
    await probe.holdNextStart()

    await lifecycle.schedule(.services, after: .zero)
    try await waitUntil("the services restart part-way") { await probe.isHolding }
    await lifecycle.schedule(.process, after: .zero)
    await probe.release()

    try await waitUntil("the process restart") { await probe.log.contains("process") }
    #expect(await probe.log == ["start", "process"])
    await lifecycle.stop()
    withExtendedLifetime(registry) {}
  }

  @Test("Stopping cancels a restart still waiting, and refuses one asked for after")
  func stopCancelsAWaitingRestart() async throws {
    let probe = RestartProbe()
    let (lifecycle, registry) = try await lifecycle(probe)

    await lifecycle.schedule(.services, after: .milliseconds(50))
    await lifecycle.stop()
    await lifecycle.schedule(.services, after: .zero)

    // Past the canceled restart's delay, so it would have run by now.
    try await Task.sleep(for: .milliseconds(150))
    #expect(await probe.log.isEmpty)
    withExtendedLifetime(registry) {}
  }

  @Test("Stopping waits for a restart already running, so its start cannot land after")
  func stopWaitsForARestartInFlight() async throws {
    let probe = RestartProbe()
    let (lifecycle, registry) = try await lifecycle(probe)
    await probe.holdNextStart()

    await lifecycle.schedule(.services, after: .zero)
    try await waitUntil("the services restart part-way") { await probe.isHolding }

    async let stopped: Void = lifecycle.stop()
    await probe.release()
    await stopped
    // The stop the server performs next, after the lifecycle's.
    await registry.stopAll()

    #expect(await probe.log == ["start", "stop"])
  }

  /// The running server's source, and the body of its one teardown.
  private func runningServer() throws -> (code: String, tearDown: Substring) {
    let file = try SourceScanner.file(
      "Sources/BlueBubblesServerCore/Composition/ServerComposition+RunningServer.swift")
    let code = file.code
    let tearDown = try #require(
      code.range(of: "private func tearDown(as component: String) async {"),
      "RunningServer's teardown was not found; this test reads it by that signature")
    return (code, code[tearDown.upperBound...])
  }

  /// The ordering the test above proves on a lifecycle and a registry, held where the server
  /// makes it. Read as text because a `RunningServer` comes only from `assemble`, which builds
  /// the whole server over the real `chat.db` and Keychain.
  ///
  /// Every anchor is REQUIRED: an anchor renamed away must fail here, never skip the order
  /// check it was there for.
  @Test("The running server stops the lifecycle before it stops the services")
  func runningServerStopsTheLifecycleFirst() throws {
    let body = try runningServer().tearDown
    let lifecycle = try #require(
      body.range(of: "control.stopLifecycle()"), "the teardown never stops the lifecycle")
    let services = try #require(
      body.range(of: "registry.stopAll()"), "the teardown never stops the services")
    #expect(lifecycle.lowerBound < services.lowerBound)
  }

  /// A start that fails and a stop are unwound by the same steps. The failure path was a copy
  /// of the stop, and the copy had lost the event flush and the access-control flush, so a
  /// block made during a start that then failed was never persisted.
  @Test("A failed start and a stop run the same teardown, which flushes before the services go")
  func failedStartAndStopShareTheTeardown() throws {
    let (code, body) = try runningServer()

    let stop = try #require(code.range(of: "package func stop() async {"))
    let stopBody = code[stop.upperBound...].prefix { $0 != "}" }
    #expect(stopBody.contains("tearDown(as:"), "RunningServer.stop() does not run the teardown")

    let start = try #require(code.range(of: "package func start() async throws {"))
    let failure = try #require(
      code[start.upperBound...].range(of: "} catch {"), "start() no longer unwinds a failure")
    let failureBody = code[failure.upperBound...].prefix(while: { $0 != "}" })
    #expect(
      failureBody.contains("tearDown(as:"), "a failed start does not run the same teardown")
    #expect(
      !failureBody.contains("registry.stopAll()"),
      "a failed start stops the services itself rather than through the teardown")

    let stopAll = try #require(body.range(of: "registry.stopAll()"))
    for step in [
      "events.flushPending(", "accessControl.flushPersistedState()",
    ] {
      let found = try #require(body.range(of: step), "the teardown never calls \(step)")
      #expect(found.lowerBound < stopAll.lowerBound, "\(step) must run before the services stop")
    }
    for step in [
      "collaborators.stopCoordinators()", "uploads.stopSweeping()",
      "attachmentConversion.stopSweeping()", "metrics.stop()",
    ] {
      let found = try #require(body.range(of: step), "the teardown never calls \(step)")
      #expect(stopAll.lowerBound < found.lowerBound, "\(step) must run after the services stop")
    }
  }
}
