//  TunnelSupervisor
//  Runs one connection method: builds its provider, connects it, and carries out what
//  `TunnelMachine` decides for everything that happens after.
//
//  The one owner of a method's provider and of every wait between attempts. Nothing else
//  retries a tunnel: the provider reports a drop and does not bring itself back, the registry's
//  restart policy is never reached because a start never throws, and a returning network is an
//  event here rather than a restart from outside. So a reconnect in progress is never torn
//  down by another one, and the "has stopped" notice has one source.
//
//  **Every callback carries the generation it was made for.** Each attempt starts a new
//  generation, and so does a stop; a provider's observer, a timer and an attempt finishing all
//  check theirs before they act. A provider replaced by a restart can still report a drop or an
//  address on its way out, and acted on it would knock over its successor or publish an
//  address nothing is serving.
//
//  The clock is injected, so a test moves the pace by hand rather than sleeping it out.

import BBCore
import BBServiceKit
import Foundation
import Logging

/// What building a provider came to, before anything is connected.
package enum TunnelAttempt: Sendable {
  case ready(any ProxyProviding)
  /// Only a person can fix it. `awaitingTool` when a program arriving does.
  case needsPerson(reason: ServiceHealth.Reason, awaitingTool: Bool)
  /// The provider's own end failed; tried again on the pace.
  case providerUnavailable(reason: ServiceHealth.Reason, detail: String)
}

/// What the supervisor tells its owner, which turns each into a notice or a health report.
package struct TunnelReports: Sendable {
  /// An address to publish: the first, or a new one the provider moved to.
  package let addressChanged: @Sendable (String) async -> Void
  /// A step only a person can take.
  package let attentionRequired: @Sendable (ProxyAttention) async -> Void
  /// The fast retries are spent. Carries the last failure, as a sentence.
  package let stillDown: @Sendable (String) async -> Void
  /// Anything the state or the address depends on has moved.
  package let stateChanged: @Sendable () async -> Void

  package init(
    addressChanged: @escaping @Sendable (String) async -> Void = { _ in },
    attentionRequired: @escaping @Sendable (ProxyAttention) async -> Void = { _ in },
    stillDown: @escaping @Sendable (String) async -> Void = { _ in },
    stateChanged: @escaping @Sendable () async -> Void = {}
  ) {
    self.addressChanged = addressChanged
    self.attentionRequired = attentionRequired
    self.stillDown = stillDown
    self.stateChanged = stateChanged
  }
}

/// One connection method's provider, and the only thing that ever retries it.
package actor TunnelSupervisor {

  private var machine: TunnelMachine
  private let identifier: ServiceIdentifier
  /// Makes a provider from the method's current settings, or says why it cannot. Handed in by
  /// `start(building:)` and called for every attempt, so an attempt after a replaced program
  /// runs the new one.
  private var build: @Sendable () async -> TunnelAttempt = {
    .needsPerson(reason: .notStarted, awaitingTool: false)
  }
  private let reports: TunnelReports
  private let refreshPolicy: RefreshPolicy
  /// Supplied by the HTTP layer, so a session restart waits for real client activity to stop.
  private let lastConnectionAt: @Sendable () async -> Date?
  private let logger: Logger
  /// Time on the injected clock, as an offset from when this supervisor was made.
  private let now: @Sendable () -> Duration
  private let sleep: @Sendable (Duration) async throws -> Void

  /// The provider whose address is published, or that is up and still working.
  private var provider: (any ProxyProviding)?
  /// The provider an attempt has built and is connecting, so a stop can cut the connect short.
  private var connecting: (any ProxyProviding)?
  private var generation: UInt64 = 0
  private var connectedAt: Duration?
  private var lastAttemptAt: Duration?
  private var retryAt: Duration?

  /// The attempt in flight.
  private let attemptTask = OwnedTask()
  /// The wait before the next attempt.
  private let retryTimer = OwnedTask()
  /// The wait before a session restart, for a provider that declares one.
  private let refreshTimer = OwnedTask()

  /// - Parameter clock: the clock every wait is measured on.
  package init<C: Clock<Duration>>(
    identifier: ServiceIdentifier,
    pace: ProxyRetryPace = .standard,
    refresh: RefreshPolicy = .default,
    clock: C = ContinuousClock(),
    logger: Logger = Logger(label: "bluebubbles.proxy"),
    lastConnectionAt: @escaping @Sendable () async -> Date? = { nil },
    reports: TunnelReports = TunnelReports()
  ) {
    self.machine = TunnelMachine(pace: pace)
    self.identifier = identifier
    self.refreshPolicy = refresh
    self.logger = logger
    self.lastConnectionAt = lastConnectionAt
    self.reports = reports
    let origin = clock.now
    self.now = { origin.duration(to: clock.now) }
    self.sleep = { try await clock.sleep(for: $0) }
  }

  // MARK: - What the owner reads

  package var state: TunnelMachine.State { machine.state }

  /// The published address, from the provider that holds it.
  package var address: String? {
    get async { await provider?.currentAddress }
  }

  /// Why there is no address yet, while the provider is up and waiting on a person.
  package var pendingReason: String? {
    if case .pending(let reason) = machine.state { return reason.sentence }
    return nil
  }

  // MARK: - Events from the owner

  /// Starts the method, from whatever it was doing, and returns once the first attempt has
  /// come to something: connected, waiting, or scheduled to try again.
  package func start(building build: @escaping @Sendable () async -> TunnelAttempt) async {
    await quiesce()
    self.build = build
    await perform(machine.handle(.start))
    await attemptTask.wait()
  }

  /// Disconnects the provider and ends every wait. Returns once nothing is left running.
  package func stop() async {
    _ = machine.handle(.stop)
    await quiesce()
    await reports.stateChanged()
  }

  /// The network came back. A method waiting to retry tries now; anything else is left alone,
  /// because a tunnel already connected or reconnecting must not be torn down for it.
  package func networkReturned() async {
    let since = lastAttemptAt.map { now() - $0 }
    await perform(machine.handle(.networkReturned(sinceLastAttempt: since)))
  }

  /// The network settled after moving. Passed to the running provider, for one whose address
  /// is this Mac's own; never a reason to reconnect.
  package func networkChanged() async {
    await provider?.networkChanged()
  }

  /// The program a refused start was waiting for is now available.
  package func toolArrived() async {
    await perform(machine.handle(.toolArrived))
  }

  /// The program the method runs was replaced.
  package func programReplaced() async {
    logger.info(
      "The program this connection method runs was replaced; restarting it",
      metadata: ["kind": .string(identifier.shortName)])
    await perform(machine.handle(.programReplaced))
  }

  // MARK: - Carrying out the machine's decisions

  private func perform(_ effects: [TunnelMachine.Effect]) async {
    var beginsAttempt = false
    for effect in effects {
      switch effect {
      case .attempt:
        beginsAttempt = true
      case .wait(let delay):
        scheduleRetry(after: delay)
      case .waitAtMost(let delay):
        if let retryAt, retryAt <= now() + delay { break }
        scheduleRetry(after: delay)
      case .announceStillDown(let detail):
        logger.error(
          "The connection method is still down; slowing down",
          metadata: ["kind": .string(identifier.shortName)])
        await reports.stillDown(detail)
      case .armRefresh:
        armRefresh()
      case .tearDown:
        // `stop` quiesces itself; the machine names it so a test can see it.
        break
      }
    }
    // Reported before the next attempt begins: this may be running inside the attempt that
    // just finished, which beginning another one replaces.
    await reports.stateChanged()
    if beginsAttempt { await beginAttempt() }
  }

  /// Tears down the provider that is running, then builds and connects another.
  private func beginAttempt() async {
    retryTimer.cancel()
    refreshTimer.cancel()
    retryAt = nil
    generation &+= 1
    let current = generation
    let previous = provider
    provider = nil
    connectedAt = nil
    lastAttemptAt = now()
    await previous?.disconnect()
    // A stop or a start can land while the old provider disconnects.
    guard current == generation else { return }
    attemptTask.run { [weak self] in
      guard let self else { return }
      let outcome = await self.attempt(current)
      await self.finish(current, outcome)
    }
  }

  /// One attempt: build a provider, connect it. Nil when the attempt was overtaken by a stop or
  /// a newer attempt, whose provider, if any, has been disconnected.
  private func attempt(_ current: UInt64) async -> TunnelMachine.Outcome? {
    let built = await build()
    guard current == generation, !Task.isCancelled else {
      if case .ready(let stale) = built { await stale.disconnect() }
      return nil
    }
    let candidate: any ProxyProviding
    switch built {
    case .needsPerson(let reason, let awaitingTool):
      return .needsPerson(reason: reason, awaitingTool: awaitingTool)
    case .providerUnavailable(let reason, let detail):
      return .providerUnavailable(reason: reason, detail: detail)
    case .ready(let provider):
      candidate = provider
    }

    connecting = candidate
    defer { if connecting === candidate { connecting = nil } }
    // Installed BEFORE connecting: a tunnel can drop between `connect()` returning and an
    // observer being attached, and that drop is the one nobody would ever hear about.
    await candidate.observe(observer(for: current))
    do {
      let address = try await candidate.connect()
      guard current == generation else {
        await candidate.disconnect()
        return nil
      }
      provider = candidate
      connectedAt = now()
      // The address is never logged: the public URL of this server is the one string a
      // pasted log must not carry.
      logger.info("Tunnel established", metadata: ["kind": .string(identifier.shortName)])
      await reports.addressChanged(address)
      return .connected
    } catch ProxyError.pending(let reason) {
      guard current == generation else {
        await candidate.disconnect()
        return nil
      }
      // Up, and still working. It publishes through the observer when it has an address.
      provider = candidate
      logger.info(
        "Tunnel is still coming up",
        metadata: ["kind": .string(identifier.shortName), "reason": .string(reason)])
      return .pending(reason: .custom(reason))
    } catch ProxyError.notConfigured(let detail) {
      await candidate.disconnect()
      return current == generation
        ? .needsPerson(reason: .custom(detail), awaitingTool: false) : nil
    } catch {
      await candidate.disconnect()
      guard current == generation, !(error is CancellationError) else { return nil }
      // A connect that throws is counted as the provider's end failing, whatever it says:
      // `tunnelFailed` carries both an unreachable vendor and an expired token, and the two
      // cannot be told apart from here.
      logger.warning(
        "The tunnel could not connect; retrying",
        metadata: [
          "kind": .string(identifier.shortName),
          "error": .string(String(describing: error)),
        ])
      return .connectFailed(detail: DiagnosticText.sentence(for: error))
    }
  }

  private func finish(_ current: UInt64, _ outcome: TunnelMachine.Outcome?) async {
    guard let outcome, current == generation else { return }
    await perform(machine.handle(.attempted(outcome)))
  }

  private func scheduleRetry(after delay: Duration) {
    let current = generation
    retryAt = now() + delay
    let sleep = sleep
    retryTimer.run { [weak self] in
      do { try await sleep(delay) } catch { return }
      await self?.retryDue(current)
    }
  }

  private func retryDue(_ current: UInt64) async {
    guard current == generation else { return }
    retryAt = nil
    await perform(machine.handle(.retryDue))
  }

  // MARK: - The session restart

  /// Restarts a provider whose sessions expire, every `interval`, once the server is idle.
  ///
  /// A restart waits for idle because restarting mid-download truncates an attachment, and
  /// stops waiting at `maximumWait` because a tunnel whose session has expired is serving
  /// nobody. One that does not come back is retried on the same pace as any other failure.
  private func armRefresh() {
    guard let provider, provider.requiresRefresh else { return }
    let current = generation
    let policy = refreshPolicy
    let sleep = sleep
    refreshTimer.run { [weak self] in
      do { try await sleep(policy.interval) } catch { return }
      guard let self, let waited = await self.waitForIdle(policy, sleep: sleep) else { return }
      await self.refreshDue(current, waitedCleanly: waited)
    }
  }

  /// Waits for the server to be idle, up to the policy's ceiling. True when it went idle,
  /// false when the wait ran out, nil when the wait was canceled.
  private func waitForIdle(
    _ policy: RefreshPolicy, sleep: @Sendable (Duration) async throws -> Void
  ) async -> Bool? {
    var waited = Duration.zero
    while waited < policy.maximumWait {
      // Cancellation ends the wait: a stopped supervisor must not go on asking.
      if Task.isCancelled { return nil }
      if policy.isIdle(lastConnectionAt: await lastConnectionAt()) { return true }
      do { try await sleep(policy.pollInterval) } catch { return nil }
      waited += policy.pollInterval
    }
    return Task.isCancelled ? nil : false
  }

  private func refreshDue(_ current: UInt64, waitedCleanly: Bool) async {
    guard current == generation else { return }
    logger.debug(
      waitedCleanly
        ? "Restarting the tunnel after its session timeout"
        : "Restarting the tunnel; it did not go idle in time",
      metadata: ["kind": .string(identifier.shortName)])
    await perform(machine.handle(.refreshDue))
  }

  // MARK: - What the provider reports

  private func observer(for current: UInt64) -> ProxyObserver {
    ProxyObserver(
      addressChanged: { [weak self] address in await self?.published(address, current) },
      attentionRequired: { [weak self] attention in
        await self?.needsAttention(attention, current)
      },
      disconnected: { [weak self] reason in await self?.dropped(reason, current) }
    )
  }

  private func published(_ address: String, _ current: UInt64) async {
    guard current == generation else { return }
    logger.info(
      "The tunnel published an address on its own",
      metadata: ["kind": .string(identifier.shortName)])
    if case .pending = machine.state { connectedAt = now() }
    await reports.addressChanged(address)
    await perform(machine.handle(.addressPublished))
  }

  private func needsAttention(_ attention: ProxyAttention, _ current: UInt64) async {
    guard current == generation else { return }
    logger.info(
      "The tunnel needs something from the user",
      metadata: ["kind": .string(identifier.shortName), "step": .string(attention.summary)])
    await reports.attentionRequired(attention)
    await perform(machine.handle(.attentionRequired(summary: attention.summary)))
  }

  private func dropped(_ reason: String, _ current: UInt64) async {
    guard current == generation else { return }
    logger.info(
      "The tunnel dropped",
      metadata: ["kind": .string(identifier.shortName), "reason": .string(reason)])
    let connectedFor = connectedAt.map { now() - $0 }
    connectedAt = nil
    await perform(machine.handle(.dropped(reason: reason, connectedFor: connectedFor)))
  }

  // MARK: - Stopping

  /// Ends everything: a new generation first, so nothing in flight acts on what it finds, then
  /// the providers, then the tasks, awaited so a restart never runs beside what it replaced.
  private func quiesce() async {
    generation &+= 1
    retryAt = nil
    connectedAt = nil
    lastAttemptAt = nil
    let inFlight = connecting
    let running = provider
    connecting = nil
    provider = nil
    // Disconnecting the provider being connected is what ends its connect: a daemon waiting
    // for its readiness line does not answer cancellation, and a stop that waited for it
    // would wait out the readiness timeout.
    await inFlight?.disconnect()
    await running?.disconnect()
    await attemptTask.stop()
    await retryTimer.stop()
    await refreshTimer.stop()
  }
}
