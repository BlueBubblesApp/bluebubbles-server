//  ServiceRegistry+Health
//  What each service reports about itself, and the stream that publishes it when it moves.
//
//  Its own file so the health model is read in one place. A service with no instance, or with
//  a start in flight, is reported from its machine (`ServiceMachine.report`); any other is
//  asked. What was last published is declared in `ServiceRegistry.swift`, because an extension
//  cannot hold stored properties.
//
//  **No lifecycle operation waits for a health read.** A transition asks for a snapshot
//  (`requestHealthPublication`) and carries on; one publisher task reads and publishes, and
//  requests that land while it reads are folded into its next pass. A `health` getter is a
//  call into a service that the registry does not control, and the getters that do real work
//  are the ones that are slow on a loaded machine: an `SMAppService` read can take tens of
//  seconds on a Mac with little memory and a spinning disk, so a snapshot awaited around each
//  start puts every getter on the critical path of startup, and startup runs to minutes while
//  each `start()` takes milliseconds.

import BBCore
import BBSettings
import Foundation
import Logging

extension ServiceRegistry {

  // MARK: - Health

  package func health() async -> [ServiceIdentifier: ServiceHealth] {
    var result: [ServiceIdentifier: ServiceHealth] = [:]
    // Every REGISTERED service, not only those in `startOrder`, which is empty until
    // `startAll()` runs, or a server that failed before startup would report no services.
    let all =
      startOrder.isEmpty
      ? slots.keys.sorted { $0.rawValue < $1.rawValue }
      : startOrder
    for id in all {
      result[id] = await healthEntry(for: id)
    }
    return result
  }

  /// One service's line in the snapshot; nil for an identifier nothing registered.
  private func healthEntry(for id: ServiceIdentifier) async -> ServiceHealth? {
    switch slots[id]?.machine.report {
    case .health(let health): health
    case .instance(let instance): await instance.health
    case nil: nil
    }
  }

  /// What a returning network should do for each registered service.
  ///
  /// A service the registry gave up on is `.restartWhenNetworkReturns` whatever it would say
  /// for itself: its start threw until the policy ran out, and a start that failed for want of
  /// a network is the case a return exists to retry. One mid-start answers nothing, since the
  /// start in flight is already the retry.
  package func recovery() async -> [ServiceIdentifier: ServiceRecovery] {
    var result: [ServiceIdentifier: ServiceRecovery] = [:]
    for id in slots.keys {
      // Read as each is reached, since every `recovery` before it suspends.
      guard let machine = slots[id]?.machine, !machine.isStarting else { continue }
      if let instance = machine.instance {
        result[id] = await instance.recovery
      } else if case .gaveUp = machine.phase {
        result[id] = .restartWhenNetworkReturns
      }
    }
    return result
  }

  /// Every service's health, again whenever any of it changes.
  ///
  /// A snapshot rather than a per-service delta, because a consumer draws the whole table
  /// and a delta would leave it reconciling. Published after every lifecycle transition the
  /// registry performs and whenever a service reports through `noteHealthChanged()`; the
  /// newest snapshot is kept for a slow consumer, so it sees the current state rather than a
  /// backlog. A consumer that needs the state before the first change reads `health()`.
  package func healthChanges() -> AsyncStream<[ServiceIdentifier: ServiceHealth]> {
    healthFollowers.stream()
  }

  /// A service's health moved on its own (a tunnel dropped, a helper connected) and the
  /// registry did not perform the transition, so it is told.
  ///
  /// Re-reads THAT service and nothing else: some `health` getters do real work (a query over
  /// the webhook table), and the search backfill reports every few seconds while it builds.
  /// Every other line is what was last published, which each lifecycle transition and the
  /// periodic sweep refresh in full.
  package func noteHealthChanged(_ id: ServiceIdentifier) async {
    guard healthFollowers.hasFollowers else { return }
    healthReadSequence &+= 1
    let ticket = healthReadSequence
    latestHealthRead[id] = ticket
    let entry = await healthEntry(for: id)
    // Drop a stale read if a newer per-service read or a newer full snapshot started while
    // this one awaited `instance.health`.
    guard latestHealthRead[id] == ticket, latestFullHealthRead < ticket else { return }
    // Read after the await, so a full publication that landed meanwhile is built on rather
    // than overwritten.
    guard var snapshot = lastPublishedHealth else { return requestHealthPublication() }
    snapshot[id] = entry
    publish(snapshot)
  }

  /// Asks for every service's health to be read and published, and returns at once.
  ///
  /// Coalesced: one publisher reads at a time, and any number of requests made while it reads
  /// cost one more pass, not one each, so a burst of transitions during startup is a handful
  /// of snapshots rather than three per service. The newest state always wins, because the
  /// pass that follows a request starts after it.
  ///
  /// Equal snapshots are not published, which is what makes the periodic sweep free for
  /// consumers: the app re-renders every row that shows a service on each snapshot. A
  /// consumer that subscribes later reads `health()` for the current state, so skipping an
  /// equal snapshot loses nobody anything.
  func requestHealthPublication() {
    guard healthFollowers.hasFollowers else { return }
    healthPublicationPending = true
    // A flag of its own rather than `healthPublisher.isRunning`: the publisher's handle is
    // cleared after its body returns, and a request landing in that gap would see a publisher
    // that has already decided it is finished, and be lost.
    guard !healthPublisherActive else { return }
    healthPublisherActive = true
    healthPublisher.run { [weak self] in await self?.drainHealthPublications() }
  }

  /// The publisher's body: reads and publishes until no request is outstanding.
  ///
  /// The loop's exit and the flag that lets the next request start a publisher are one
  /// synchronous step on the actor, so no request can fall between them.
  private func drainHealthPublications() async {
    while healthPublicationPending, !Task.isCancelled {
      healthPublicationPending = false
      healthReadSequence &+= 1
      let ticket = healthReadSequence
      latestFullHealthRead = ticket
      var snapshot = await health()
      // Preserve any fresher per-service update that landed while this full pass was reading.
      if let previous = lastPublishedHealth {
        for (id, readTicket) in latestHealthRead where readTicket > ticket {
          snapshot[id] = previous[id]
        }
      }
      publish(snapshot)
    }
    healthPublisherActive = false
  }

  private func publish(_ snapshot: [ServiceIdentifier: ServiceHealth]) {
    guard snapshot != lastPublishedHealth else { return }
    lastPublishedHealth = snapshot
    healthFollowers.send(snapshot)
  }
}
