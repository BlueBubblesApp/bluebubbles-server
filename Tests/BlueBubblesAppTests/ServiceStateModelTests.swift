//  ServiceStateModelTests
//  The services' health, the Private API runtime and the client address, followed from what
//  the server publishes.
//
//  The runtime is the part with a history. It is replaced whenever the Private API service
//  restarts, and a follow left on the replaced one reports a helper that is never coming
//  back. The container announces each runtime it publishes and withdraws, and these hold the model
//  to following that announcement: the runtime it is handed first, the one that replaces it,
//  and nothing once it is withdrawn. A switched-off runtime opens no socket, which is what
//  lets a test start one.

import BBCore
import BBInterfaces
import BBPrivateAPI
import BBServiceKit
import BBSettings
import BBTestSupport
import Foundation
import Testing

@testable import BlueBubblesApp

@Suite("Service state")
@MainActor
struct ServiceStateModelTests {

  /// Health snapshots a test publishes by hand.
  private final class Health: ServiceHealthSource {
    let broadcast = Broadcaster<[ServiceIdentifier: ServiceHealth]>(.latest)
    let current = Locked<[ServiceIdentifier: ServiceHealth]>([:])

    func healthChanges() async -> AsyncStream<[ServiceIdentifier: ServiceHealth]> {
      broadcast.stream()
    }
    func health() async -> [ServiceIdentifier: ServiceHealth] { current.withLock { $0 } }

    func publish(_ snapshot: [ServiceIdentifier: ServiceHealth]) {
      current.withLock { $0 = snapshot }
      broadcast.send(snapshot)
    }
  }

  /// A container's runtime publication, by hand.
  private final class Runtimes: PrivateAPIRuntimeProviding {
    let broadcast = Broadcaster<PrivateAPIRuntime?>(.latest)
    let current = Locked<PrivateAPIRuntime?>(nil)

    var privateAPIRuntime: PrivateAPIRuntime? { get async { current.withLock { $0 } } }
    func privateAPIRuntimeChanges() -> AsyncStream<PrivateAPIRuntime?> { broadcast.stream() }

    func publish(_ runtime: PrivateAPIRuntime?) {
      current.withLock { $0 = runtime }
      broadcast.send(runtime)
    }
  }

  private static func runtime() -> PrivateAPIRuntime {
    PrivateAPIRuntime(
      configuration: PrivateAPIConfiguration(
        isEnabled: false,
        socketPath: NSTemporaryDirectory() + "bb-observe-\(UUID().uuidString.prefix(8)).sock"
      )
    )
  }

  @Test("The runtime held at attach is followed, and so is what it publishes next")
  func followsTheRuntimeHeldAtAttach() async throws {
    let model = ServiceStateModel()
    let runtimes = Runtimes()
    let runtime = Self.runtime()
    runtimes.publish(runtime)

    model.attach(health: Health(), runtimes: runtimes, settings: try await TestSettings.store())
    try await waitUntil("the runtime's state to reach the model") {
      model.privateAPIState == .init(outcome: .notStarted)
    }

    try await runtime.start()
    try await waitUntil("the runtime's next state to reach the model") {
      model.privateAPIState?.outcome == .disabled
    }

    await model.detach()
    #expect(model.privateAPIState == nil)
  }

  @Test("A replaced runtime is followed in place of the old one, and a withdrawn one clears")
  func followsTheReplacement() async throws {
    let model = ServiceStateModel()
    let runtimes = Runtimes()
    let first = Self.runtime()
    runtimes.publish(first)
    model.attach(health: Health(), runtimes: runtimes, settings: try await TestSettings.store())
    try await waitUntil("the first runtime to be followed") { model.privateAPIState != nil }

    // The service restarted: a new runtime, which is the one followed from here on.
    let second = Self.runtime()
    runtimes.publish(second)
    try await second.start()
    try await waitUntil("the replacement's state to reach the model") {
      model.privateAPIState?.outcome == .disabled
    }

    runtimes.publish(nil)
    try await waitUntil("the withdrawal to clear the state") { model.privateAPIState == nil }
    await model.detach()
  }

  @Test("Health is seeded, then followed, and each snapshot is announced")
  func followsHealth() async throws {
    let model = ServiceStateModel()
    var announced = 0
    model.onHealthChanged = { announced += 1 }
    let health = Health()
    let first = ServiceIdentifier("test.first")
    let second = ServiceIdentifier("test.second")
    health.publish([first: .starting])

    model.attach(health: health, runtimes: Runtimes(), settings: try await TestSettings.store())
    try await waitUntil("the seed to land") { model.health(first) == .starting }
    #expect(model.startingService == first)

    health.publish([first: .running, second: .starting])
    try await waitUntil("the next snapshot to land") { model.health(first) == .running }
    #expect(model.startingService == second)
    #expect(announced >= 2)

    await model.detach()
    #expect(model.healths.isEmpty)
  }

  @Test("The client address follows the store, and clears on detach")
  func followsTheAddress() async throws {
    let model = ServiceStateModel()
    let store = try await TestSettings.store()
    model.attach(health: Health(), runtimes: Runtimes(), settings: store)
    try await waitUntil("the seed to land") { model.clientAddress.port != nil }
    #expect(model.clientAddress.published.isEmpty)

    try await store.set(Settings.serverAddress, to: "https://example.invalid")
    try await waitUntil("the published address to reach the model") {
      model.clientAddress.published == "https://example.invalid"
    }

    await model.detach()
    #expect(model.clientAddress == .unknown)
  }
}
