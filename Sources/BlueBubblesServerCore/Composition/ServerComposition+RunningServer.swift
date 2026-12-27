//  ServerComposition+RunningServer
//  The assembled server: starting it and stopping it.
//
//  Beside the composition because it is the composition's product and holds nothing the
//  composition did not build. A start that fails is unwound here rather than by the
//  caller, through the same `tearDown` a stop runs, which flushes what is still pending
//  before the services go.

import BBCore
import BBDiagnostics
import BBHTTPAPI
import BBServiceKit
import BBSettings
import Logging

/// An assembled server, not yet started.
package struct RunningServer: Sendable {
  package let context: AppContext
  /// The file the server is logging to. Held so the app's log viewer can tail it without
  /// re-deriving the path, and so a test can point both at the same temporary file.
  package let logSink: FileSink?
  package let registry: ServiceRegistry<AppContext>
  /// Routes settings writes to the services that watch them. Held for its lifetime: it
  /// owns a subscription task, and dropping it would silently stop config propagation.
  package let propagation: SettingsPropagation
  package let handlers: HandlerRegistry
  package let routeGroups: [RouteGroup]
  package let options: ServerComposition.Options
  let logger: Logger

  /// The longest either binary waits for `stop()` before it exits anyway, through
  /// `abandoning(after:interruptible:operation:)`. Long enough for an orderly shutdown,
  /// short enough not to read as a hang; macOS raises its own "prevented logout" complaint
  /// well after this. One number for the app and the CLI, so a headless server is not the
  /// one that can be held open by a wedged service.
  package static let shutdownDeadline: Duration = .seconds(8)

  /// The share of `shutdownDeadline` that delivering queued events may take. Bounded well
  /// inside it, because the access-control flush and the services' own stops come after it
  /// and are the steps an abandoned shutdown would lose.
  static let eventFlushDeadline: Duration = .seconds(3)

  /// Starts everything, in dependency order.
  package func start() async throws {
    // Mount checked before anything starts, across the WHOLE table rather than just the
    // additive groups: the v1 table is most of the routes.
    //
    // This is the guard that keeps a route in the table from shipping without a controller.
    // Nothing fills the gap in production, so a group added to the route table with its
    // handlers never registered refuses to start here, with their names in the log, rather
    // than serving a stub. `ShippingHandlerRegistryTests` holds the shipping registry to
    // zero missing in every configuration; `HTTPServer` carries the same check for a router
    // a test assembles by hand.
    let missing = handlers.missing(for: RouteTable.groups + routeGroups)
    if !missing.isEmpty {
      logger.error(
        "Route handlers are missing",
        metadata: [
          "handlers": .string(missing.map(\.rawValue).joined(separator: ", "))
        ])
      throw HTTPMountError.unregisteredHandlers(missing)
    }

    // Subscribed BEFORE the services start. A service that writes a setting during its
    // own startup (the proxy publishing its address is the live example) must not do
    // it into a stream nobody is reading yet.
    await propagation.start()

    // Anything a previous process left running. Before the proxies start, so the port
    // and the tunnel an orphan holds are free by the time the replacement asks.
    context.daemonLedger.reapOrphans(logger: logger)

    // Before the services, so the first requests and events are counted. The observer is a
    // tap on the bus, not a sink; see `EventBus.dispatchObserver`.
    let metrics = context.metrics
    await context.events.setDispatchObserver { metrics.noteDispatched($0) }
    await metrics.start(sources: context.metricSources())

    do {
      try await AuditContext.acting(as: .system(component: "startup")) {
        try await registry.startAll()
      }
    } catch {
      // A start that fails is unwound HERE, not left to the caller. The app stops the
      // composition when its start throws; the command line does not, and went on to exit
      // with the settings pump and the metrics ticker running and the availability span this
      // start opened never closed. The unwind is `tearDown`, the same sequence `stop()` runs,
      // so the two cannot drift: a service that came up before the failure may have queued
      // events and access-control writes, and those are flushed here as they are on a stop.
      // `stopAll` stops each service that came up, in reverse start order, and passes over
      // one that never did, so it is right whatever point `startAll` reached.
      logger.error(
        "The server did not start; stopping what had started",
        metadata: ["error": .string(String(describing: error))])
      await tearDown(as: "startup")
      throw error
    }
    logger.info("Server started")
    await settleUnansweredContacts()
  }

  /// What this launch does about a Contacts permission nobody has answered. The decision and
  /// its reasons are `UnansweredContacts`.
  private func settleUnansweredContacts() async {
    guard await context.permissions.check(.contacts) == .notDetermined else { return }
    switch UnansweredContacts.onStart(
      hasWindow: !options.headless,
      isOnboardingComplete: await context.settings.get(Settings.onboardingComplete))
    {
    case .leaveToOnboarding:
      break
    case .ask:
      await context.permissions.beginAskingIfNeverAsked(.contacts)
    case .notify:
      await context.alerts.raise(UnansweredContacts.notice)
    }
  }

  /// Setup has ended on a server already up, so the check at start has been and gone. A Contacts
  /// its step's button was never pressed for gets the notice now, not at the next launch.
  package func setupFinished() async {
    guard await context.permissions.check(.contacts) == .notDetermined else { return }
    await context.alerts.raise(UnansweredContacts.notice)
  }

  /// Stops everything, in exactly the reverse of the start order.
  package func stop() async {
    await tearDown(as: "shutdown")
    logger.info("Server stopped")
  }

  /// Undoes `start()`, from wherever it got to. The one sequence both a stop and a start that
  /// failed run, so a step added to one cannot be missing from the other.
  ///
  /// - Parameter component: who the audit log records the service stops as: `startup` for a
  ///   start being unwound, `shutdown` for a stop.
  private func tearDown(as component: String) async {
    // First, so a restart a client asked for cannot run its `startAll` after the `stopAll`
    // below and bring every service back on a stopped server. One already running is
    // finished first; one still waiting is canceled.
    await context.control.stopLifecycle()
    await propagation.stop()
    // Before the sinks stop: a FindMy position held by the rate limiter is the newest one
    // there is, and it can only reach a socket that is still open. Bounded: a webhook that
    // never answers would otherwise hold the whole shutdown for its whole queue.
    await context.events.flushPending(within: Self.eventFlushDeadline)
    // And before the process goes: a block or an unblock made seconds ago may still be
    // queued for its table rewrite, and the whole point of persisting it is that it
    // survives the restart. Same argument as the line above, about durable state rather
    // than deliverable state.
    await context.accessControl.flushPersistedState()
    await AuditContext.acting(as: .system(component: component)) {
      await registry.stopAll()
    }
    // After the services, so a coordinator a handler built (a FaceTime hand-off, an app
    // restart in flight) stops with the server rather than polling a helper that has gone.
    // Only what was built is stopped; nothing is built to be stopped.
    await context.collaborators.stopCoordinators()
    // After the services and the handlers they serve, which are what start a sweep: one
    // started by the last upload or conversion finishes before the server says it stopped.
    await context.uploads.stopSweeping()
    await context.attachmentConversion.stopSweeping()
    // After the services, so the last minute includes their shutdown, and so the server's
    // availability span ends when the server actually did.
    await context.metrics.stop()
    await context.events.setDispatchObserver(nil)
  }
}
