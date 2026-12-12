//  ServiceStateModel
//  What the services are doing, followed for the life of the server: each one's health, the
//  Private API runtime's state, and the address clients connect to.
//
//  Three follows, one concern: every row that says whether a service is up, every page that
//  says whether the helper is connected, and every screen that shows the address read here.
//  None is polled and none is per view. The registry publishes a health snapshot on every
//  transition it performs, and a service whose health moves on its own reports it; the
//  container announces each Private API runtime it publishes and withdraws
//  (`PrivateAPIRuntimeProviding.privateAPIRuntimeChanges()`); the connection method writes
//  the address into the settings store on every connect and reconnect.
//
//  **Attached BEFORE the services start.** The registry publishes a snapshot on every
//  transition it makes while coming up, so following it here is what turns the longest step
//  of startup into visible progress (`onHealthChanged`, which `AppModel` turns into the
//  `StartupStage`). The runtime is published by the Private API service as it starts, before
//  injection finishes, so following the container from the start is what shows that service
//  connecting rather than switched off.

import BBCore
import BBInterfaces
import BBPrivateAPI
import BBServiceKit
import BBSettings
import Foundation
import Observation

/// The registry's health, as a stream and a read: what `ServiceStateModel` follows.
///
/// A protocol so a test can publish snapshots without a registry, which needs a whole
/// container to build.
protocol ServiceHealthSource: Sendable {
  func healthChanges() async -> AsyncStream<[ServiceIdentifier: ServiceHealth]>
  func health() async -> [ServiceIdentifier: ServiceHealth]
}

extension ServiceRegistry: ServiceHealthSource {}

@Observable
@MainActor
final class ServiceStateModel {

  /// The registry's view of each service. Empty when there is no server.
  private(set) var healths: [ServiceIdentifier: ServiceHealth] = [:]

  /// The Private API runtime's state, while the container holds one. Nil when there is no
  /// runtime to follow.
  private(set) var privateAPIState: PrivateAPIRuntime.State?

  /// The address clients connect to, as the running connection method last published it,
  /// and the listener's port. `.unknown` when there is no server. A screen draws it with
  /// `ServerAddressRow`.
  private(set) var clientAddress = ClientAddress.unknown

  /// Told after every health snapshot lands. `AppModel` names the service in flight from it
  /// while the server is coming up.
  @ObservationIgnored var onHealthChanged: (@MainActor () -> Void)?

  private let healthStream = OwnedTask()
  private let runtimeStream = OwnedTask()
  private let stateStream = OwnedTask()
  private let addressStream = OwnedTask()

  func health(_ id: ServiceIdentifier) -> ServiceHealth? { healths[id] }

  /// The service the registry has in flight, if any: the one a start is waiting on.
  ///
  /// Sorted, so two services starting at once (nothing forbids it) do not make a label read
  /// from this flicker between them on every snapshot.
  var startingService: ServiceIdentifier? {
    healths
      .filter { $0.value == .starting }
      .keys
      .sorted { $0.rawValue < $1.rawValue }
      .first
  }

  /// Follows all three. Each subscribes BEFORE its seed read, so a change landing between
  /// the two is not lost.
  func attach(
    health source: any ServiceHealthSource,
    runtimes: any PrivateAPIRuntimeProviding,
    settings store: SettingsStore
  ) {
    healthStream.run { @MainActor [weak self] in
      let snapshots = await source.healthChanges()
      guard let model = self else { return }
      model.apply(await source.health())
      for await snapshot in snapshots {
        guard let model = self else { return }
        model.apply(snapshot)
      }
    }
    runtimeStream.run { @MainActor [weak self] in
      let changes = runtimes.privateAPIRuntimeChanges()
      guard let model = self else { return }
      await model.follow(runtime: await runtimes.privateAPIRuntime)
      for await runtime in changes {
        guard let model = self else { return }
        await model.follow(runtime: runtime)
      }
    }
    let keys: Set<String> = [Settings.serverAddress.key, Settings.socketPort.key]
    addressStream.run { @MainActor [weak self] in
      let changes = await store.changes()
      guard let model = self else { return }
      model.clientAddress = await Self.readClientAddress(store)
      for await change in changes where change.intersects(keys) {
        let address = await Self.readClientAddress(store)
        guard let model = self else { return }
        model.clientAddress = address
      }
    }
  }

  /// Stops every follow and clears what each held, so a stopped server shows nothing stale.
  ///
  /// The runtime follow stops before the state follow it points, so it cannot point a new one
  /// after the state follow has stopped; each stop waits for its body to return, so nothing a
  /// follow read lands after the clear.
  func detach() async {
    await healthStream.stop()
    await runtimeStream.stop()
    await stateStream.stop()
    await addressStream.stop()
    healths = [:]
    privateAPIState = nil
    clientAddress = .unknown
  }

  private func apply(_ snapshot: [ServiceIdentifier: ServiceHealth]) {
    // The registry already withholds an equal snapshot; this is the same rule at this end,
    // for the seed read racing the first publication.
    if snapshot != healths { healths = snapshot }
    onHealthChanged?()
  }

  /// Points the state follow at `runtime`, or clears it when there is none.
  ///
  /// Waits for the follow it replaces to return, so the old runtime's last state cannot land
  /// on top of the new one's seed.
  private func follow(runtime: PrivateAPIRuntime?) async {
    await stateStream.stop()
    guard let runtime else {
      privateAPIState = nil
      return
    }
    guard !Task.isCancelled else { return }
    stateStream.run { @MainActor [weak self] in
      let states = await runtime.states()
      guard let model = self else { return }
      model.privateAPIState = await runtime.state
      for await state in states {
        guard let model = self else { return }
        model.privateAPIState = state
      }
    }
  }

  private static func readClientAddress(_ store: SettingsStore) async -> ClientAddress {
    ClientAddress(
      published: await store.get(Settings.serverAddress),
      port: await store.get(Settings.socketPort))
  }
}
