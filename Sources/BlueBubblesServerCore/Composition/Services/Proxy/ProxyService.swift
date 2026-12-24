//  ProxyServices
//  One service per connection method, in an exclusive category.
//
//  An enum of connection methods could not say the things the model needs it to say: that
//  these six are the same KIND of thing, that only one may run at a time, that four of them
//  run a program and two do not, or that each has its own configuration. Most importantly it
//  could not be EXTENDED: a third-party tunnel cannot add a case to an enum compiled into
//  this binary, so "plugins" could never include a connection method.
//
//  As six services in an exclusive category, all of that falls out: the registry starts them
//  all, five decline through `canRun`, and the validator reports it if two are somehow enabled
//  at once. Selection is "which service in this category is enabled", which is a question a
//  plugin can answer about itself.
//
//  The shared behavior lives in `ProxyService<Method>` and each method supplies only a
//  manifest and a provider, deliberately thin, because that pair is the shape a plugin will
//  have.
//
//  It is a GENERIC over a descriptor rather than a base class with overrides, and the
//  difference is not stylistic. An abstract `class var manifest` has to trap when nobody
//  overrides it, so "forgot to override" is a crash at start-up instead of a compile error,
//  and a plugin author is exactly the person who will forget. It also forced every subclass to
//  restate `@unchecked Sendable`, because a non-final class cannot be checked.
//
//  It also has a trap this shape makes unrepresentable: a scope built in a protocol
//  extension resolves `Self.manifest` STATICALLY, against the type that declared the
//  conformance (the abstract base) so every connection method reaching for a core setting
//  crashes at launch. `ProxyHost` carries the manifest as a stored property and
//  `Method.manifest` is a static requirement, so there is no `Self` left to bind wrongly.
//
//  See `docs/agents/architecture.md` and `docs/EVENTS.md`.

import BBBuiltIns
import BBCore
import BBDiagnostics
import BBInterfaces
import BBProxy
import BBServiceKit
import BBSettings
import BBSystem
import BBTooling
import Foundation
import Logging

/// What a connection method supplies. Everything else is `ProxyService`.
///
/// A protocol with two static requirements rather than a class to subclass: a method that
/// forgets one does not compile, where a missing override on a base class traps at start-up.
protocol ProxyMethod: Sendable {
  static var manifest: ServiceManifest { get }

  /// The handles for the manifest's own fields, which `ProxyHost` reads by key path, so a
  /// method naming a field its set does not declare, or another method's field, does not
  /// compile.
  associatedtype Fields: ServiceFields

  /// Builds this method's provider, or says why it cannot; see `ProxyStart`.
  static func makeProvider(_ host: ProxyHost<Fields>) async -> ProxyStart

  /// How fast to try again while the method cannot connect, whichever way it is down. Every
  /// method uses `ProxyRetryPace.standard`; a test supplies a faster one.
  static var retryPace: ProxyRetryPace { get }
}

extension ProxyMethod {
  static var retryPace: ProxyRetryPace { .standard }
}

/// What a connection method's `makeProvider` decided, and so whether this server tries again.
///
/// Two ways to fail, because they need opposite answers:
///
///   - **Something only a person can fix**: the binary is missing, a token is empty or was
///     rejected, a file cannot be read. Retrying re-raises the same alert and fixes nothing.
///     What does fix it restarts the method on its own: an edit to its settings restarts the
///     service, and a program arriving is followed (`ToolWait`), because installing one
///     writes no setting.
///   - **The provider's own end failed**: zrok's API could not be reached or answered with
///     an error, a tunnel could not connect. Nothing on this Mac is wrong, so this server
///     keeps trying for as long as the method is selected, and comes back when the provider
///     does. The registry's restart budget cannot do this: it ends, and an outage longer
///     than the budget would leave the server unreachable until somebody restarted it.
///
/// Only `.ready` is constructed by a method. Both failures are built by `ProxyHost`, whose
/// doors log and alert as each case needs, so a method cannot decline in silence.
struct ProxyStart: Sendable {
  fileprivate enum Kind: Sendable {
    case ready(any ProxyProviding)
    /// `awaiting` is set when what the person has to do is give this method a program, so
    /// `ProxyService` can try again the moment one appears rather than waiting for an edit
    /// that installing a program never makes.
    case needsPerson(reason: String, awaiting: ToolWait?)
    case providerUnavailable(reason: String, detail: String)
  }

  /// A refusal that a program appearing would answer, and the notice to withdraw when it does.
  struct ToolWait: Sendable, Equatable {
    enum Need: Sendable, Equatable {
      /// The method's declared program itself.
      case executable
      /// A companion that ships beside it, such as Tailscale's `tailscale` beside `tailscaled`.
      case companion(String)
    }

    let need: Need
    let alertKey: AlertKey
  }

  fileprivate let kind: Kind

  static func ready(_ provider: any ProxyProviding) -> ProxyStart {
    ProxyStart(kind: .ready(provider))
  }
}

/// What a method is handed to build its provider with.
///
/// The shared helpers are on a value passed IN rather than inherited, which is what lets
/// `makeProvider` be a static on an enum: a method is data plus one function, with no
/// instance and nothing to override.
struct ProxyHost<Fields: ServiceFields>: Sendable {

  /// This service's scoped settings, resolved against the METHOD's manifest.
  ///
  /// Correct by construction: the manifest is a stored property of this value, so there is
  /// no `Self` to bind to the wrong type. See the file header.
  let scoped: ScopedSettings
  let alerts: AlertCenter
  let logger: Logger
  let tools: ToolManager
  /// What a daemon-backed provider records its process to. Passed to every `Tunnels`
  /// factory, which takes no default; see `ServerComposition.SharedServices.daemonLedger`.
  let daemonLedger: DaemonLedger
  let manifest: ServiceManifest

  /// This service's own setting, read from its namespace as its handle's type, named by key
  /// path into the method's field set (`host.own(\.region)`; see `ManifestFields.swift`).
  ///
  /// No entitlement needed and none possible to forget: ownership is the key's prefix, and
  /// the key path's root is this method's `Fields`, so a method cannot name another's field.
  func own<Value>(_ field: KeyPath<Fields, ManifestField<Value>>) async -> Value {
    await scoped.own(field)
  }

  /// Stores one of this method's own fields, as the METHOD rather than as a person.
  ///
  /// `ProxyService.apply` restarts on a change to any field it watches, which is right for
  /// an edit and wrong for a value the running method just stored itself: zrok saving the
  /// token of the share it reserved restarted the tunnel while it was still starting. The
  /// scope tags the write with this service as its writer, and the registry routes a change
  /// to every watcher except its writer, so this never reaches `apply`. The same field edited
  /// by a person carries no writer, and still restarts.
  func setOwn<Value>(_ value: Value, field: KeyPath<Fields, ManifestField<Value>>) async throws {
    try await scoped.setOwn(value, field: field)
  }

  /// This service's own setting, or a fallback when it has never been written.
  ///
  /// `seedDefaults` fills a `select` in on first run, so this normally returns the stored
  /// value. It matters on the upgrade path: a field added to a manifest that a user already
  /// has configuration for is unset until the next seed, and an empty string passed on to
  /// cloudflared as `--protocol ''` is worse than the default it was meant to be.
  func ownOrDefault(_ field: KeyPath<Fields, ManifestField<String>>, _ fallback: String) async
    -> String
  {
    let value = await own(field).trimmingCharacters(in: .whitespaces)
    return value.isEmpty ? fallback : value
  }

  /// The executable for this connection method's declared program.
  ///
  /// One line at each call site, and the resolution behind it (a binary the user pointed at,
  /// then the managed install, then whatever the app bundle happens to ship) is the same for
  /// every service that declares a tool, including one we did not write. That is the whole
  /// reason the tool is declared in the manifest rather than looked up by name here: a
  /// third-party connection method gets this by declaring, not by shipping code.
  func toolExecutable() async -> String? {
    guard let tool = manifest.tools.first else { return nil }
    return await tools.executablePath(for: tool.toolID)
  }

  /// One of the declared program's companion executables (the CLI that ships beside a
  /// daemon) resolved by the same tool manager, from the same install.
  func companionExecutable(named name: String) async -> String? {
    guard let tool = manifest.tools.first else { return nil }
    return await tools.companionExecutablePath(for: tool.toolID, named: name)
  }

  /// The port to forward to: a CORE setting, so it goes through the scope and every
  /// connection method has to declare `.readSettings([Settings.socketPort])` for it. They all
  /// do; the declaration is what makes that visible on their permissions list.
  func forwardedPort() async -> Int {
    await scoped.valueOrDefault(Settings.socketPort)
  }

  /// Whether the local server speaks TLS, so the tunnel forwards to `https://` rather than
  /// into a port that will not answer in plaintext. A core setting, declared by each method
  /// that reads it, like `socket_port`.
  func originUsesTLS() async -> Bool {
    await scoped.valueOrDefault(Settings.useCustomCertificate)
  }

  /// Declines to start for a reason only a person can fix, and tells them. Not retried.
  ///
  /// **The body must NEVER quote a credential.** An alert is shown on screen, written to the
  /// log and carried in a diagnostic report, which is three more places than a token belongs.
  func needsAttention(title: String, body: String, key: String) async -> ProxyStart {
    await raiseAttention(title: title, body: body, key: key)
    return ProxyStart(kind: .needsPerson(reason: title, awaiting: nil))
  }

  /// Declines because a companion program that ships beside this method's own is missing.
  /// Not retried on a timer, but tried again the moment the tool manager has the companion,
  /// which a reinstall gives it.
  func companionMissing(
    _ name: String, title: String, body: String, key: String
  ) async -> ProxyStart {
    await raiseAttention(title: title, body: body, key: key)
    return ProxyStart(
      kind: .needsPerson(
        reason: title,
        awaiting: ProxyStart.ToolWait(need: .companion(name), alertKey: attentionKey(key))))
  }

  private func attentionKey(_ key: String) -> AlertKey {
    ProxyAttentionAlerts.Key.refusal(key).dedupeKey(for: manifest.id)
  }

  private func raiseAttention(title: String, body: String, key: String) async {
    // The log names which check refused, by key; the sentence is the alert's, and a log
    // line is no place for whatever the person typed into the field it names.
    logger.warning(
      "Connection method cannot start",
      metadata: [
        "connectionMethod": .string(manifest.id.rawValue),
        "reason": .string(key),
      ])
    await alerts.raise(
      UserAlert(
        severity: .warning,
        title: title,
        body: body,
        source: .connection,
        actions: [.openSettings(.settings)],
        dedupeKey: attentionKey(key)
      )
    )
  }

  /// Declines because this method's program is not installed. Not retried on a timer, but
  /// tried again the moment the tool manager has a program: installed from the app or the
  /// API, found by a scan, or a binary the person pointed at.
  ///
  /// The remedy travels with the problem: the program is a managed tool, so the alert offers
  /// to install it rather than describing a state and leaving the user to find the button.
  /// Cloudflare is the DEFAULT method, so a missing binary that said nothing would leave a
  /// connection method selected and a server nobody can reach.
  func toolMissing() async -> ProxyStart {
    let name = manifest.name
    logger.error(
      "The selected connection method has no usable binary",
      metadata: ["connectionMethod": .string(manifest.id.rawValue)]
    )
    let body: String
    let actions: [AlertAction]
    if let tool = manifest.tools.first {
      body =
        "\(name) needs the \(tool.displayName) program, which is not installed "
        + "on this Mac, so no address is being published. Install it and the "
        + "tunnel starts on its own."
      actions = [.installTool(id: tool.id)]
    } else {
      body =
        "This server cannot start \(name) because its program is not installed, "
        + "so no address is being published. Choose a different connection method, "
        + "or install the program and restart."
      actions = [.openSettings(.settings)]
    }
    await alerts.raise(
      UserAlert(
        severity: .error,
        title: "\(name) is selected but not installed",
        body: body,
        source: .connection,
        actions: actions,
        dedupeKey: toolMissingKey,
        // Re-checked at every start, so the fresh answer replaces this one rather than
        // sitting behind it.
        isDurable: false
      )
    )
    return ProxyStart(
      kind: .needsPerson(
        reason: "\(name) is not installed",
        awaiting: ProxyStart.ToolWait(need: .executable, alertKey: toolMissingKey)
      ))
  }

  private var toolMissingKey: AlertKey {
    ProxyAttentionAlerts.Key.toolMissing.dedupeKey(for: manifest.id)
  }

  /// Declines because the provider's own end failed. Retried by the method's
  /// `TunnelSupervisor` until it recovers; see `ProxyStart`.
  ///
  /// Logged, not alerted: most outages are over within a retry or two, and a notice for each
  /// one would teach people to ignore the notice. The supervisor reports one if the fast
  /// retries are spent.
  ///
  /// - Parameters:
  ///   - reason: one line for the connection row, such as "zrok could not be reached".
  ///   - detail: what the provider said, for the notice raised if the outage lasts. Never a
  ///     credential, for the reason `needsAttention` gives.
  func providerUnavailable(_ reason: String, detail: String) -> ProxyStart {
    logger.warning(
      "The connection method's provider is unavailable; retrying",
      metadata: ["connectionMethod": .string(manifest.id.rawValue)])
    return ProxyStart(kind: .providerUnavailable(reason: reason, detail: detail))
  }
}

/// What every connection method's service is built from.
///
/// A value rather than a composition of capabilities: the members are one job's plumbing (the
/// notices, the programs, the daemons it spawns, the network it follows and the address it
/// publishes), and a test builds the service from these rather than from a whole server.
struct ProxyServiceHost: Sendable {
  /// Asked for the method's own scope, with the method's own manifest, by the service.
  let scopes: any ScopedSettingsProviding
  let alerts: AlertCenter
  let logger: Logger
  let tools: ToolManager
  /// Where a method's daemon records its pid; see `ServerComposition.SharedServices.daemonLedger`.
  let daemonLedger: DaemonLedger
  /// When a client was last heard from, so a scheduled refresh does not recycle a tunnel in
  /// the middle of a download.
  let clientActivity: ClientActivityTracker
  /// Told on every supervisor state change: `health` reads that state.
  let healthReporter: any HealthChangeReporting
  let networkPath: NetworkPathObserver
  /// Stores and announces the method's address; see `ServerAddressPublisher`.
  let serverAddressPublisher: ServerAddressPublisher
}

extension ProxyServiceHost {
  /// The composition root's projection.
  init(_ context: AppContext) {
    self.init(
      scopes: context, alerts: context.alerts, logger: context.logger, tools: context.tools,
      daemonLedger: context.daemonLedger, clientActivity: context.clientActivity,
      healthReporter: context, networkPath: context.networkPath,
      serverAddressPublisher: context.serverAddressPublisher)
  }
}

/// One connection method, running. Generic over the method so there is nothing to override.
///
/// A thin adapter over `TunnelSupervisor`, which owns the provider and every retry. What is
/// left here is what the supervisor cannot know from inside `BBProxy`: how a provider is built
/// (`Method.makeProvider`), the notices a person reads, the tool manager and the network
/// observer, whose changes it hands on as events.
actor ProxyService<Method: ProxyMethod>: Service, ConfigurableService,
  GatedService
{

  static var manifest: ServiceManifest { Method.manifest }

  /// The manifest's own fields and declared reads, plus the selection.
  ///
  /// `connection_method` is added here rather than declared by each method because it is
  /// THIS generic that reads it, in `canRun`: a method's manifest describes the method. It
  /// is what lets switching connection method stop the one that was running.
  static var watchedSettings: Set<String> {
    manifestWatchedSettings.union([Settings.connectionMethod.key])
  }

  /// Never, because there is nothing for it to do: `start` does not throw. A method that
  /// cannot connect is retried by its supervisor, for as long as it is selected, on one pace;
  /// a registry budget beside it would be a second retry layer, and one that ends.
  static var restartPolicy: RestartPolicy { .never }

  typealias Host = ProxyServiceHost

  private let scoped: ScopedSettings
  private let alerts: AlertCenter
  private let logger: Logger
  private let tools: ToolManager
  private let daemonLedger: DaemonLedger
  let supervisor: TunnelSupervisor

  /// Hands the supervisor what the tool manager reports: a missing program arriving, or the
  /// running one replaced. See `followTools`.
  private let toolWatch = OwnedTask()
  /// Hands the supervisor what the network observer reports; see `followNetwork`.
  private let networkWatch = OwnedTask()
  private let networkPath: NetworkPathObserver

  /// The program the latest attempt was built with, until the tool manager reports it
  /// replaced. Nil for a method that declares none, and once a replacement has been reported.
  private var program: Program?
  /// What the latest refusal is waiting for, when a program arriving answers it.
  private var awaiting: ProxyStart.ToolWait?

  init(host: Host) {
    self.init(host: host, clock: ContinuousClock())
  }

  /// - Parameter clock: every wait between attempts is measured on it; a test moves it.
  init<C: Clock<Duration>>(host: Host, clock: C) {
    let scoped = host.scopes.scopedSettings(for: Self.manifest)
    let clientActivity = host.clientActivity
    self.scoped = scoped
    self.alerts = host.alerts
    self.logger = host.logger
    self.tools = host.tools
    self.daemonLedger = host.daemonLedger
    self.networkPath = host.networkPath
    self.supervisor = TunnelSupervisor(
      identifier: Self.manifest.id,
      pace: Method.retryPace,
      clock: clock,
      logger: host.logger,
      lastConnectionAt: { clientActivity.last },
      reports: Self.reports(host: host, scoped: scoped)
    )
  }

  /// What the supervisor reports, turned into the address clients learn and the notices a
  /// person reads.
  private static func reports(host: Host, scoped: ScopedSettings) -> TunnelReports {
    TunnelReports(
      addressChanged: addressChanged(
        alerts: host.alerts, publisher: host.serverAddressPublisher, scoped: scoped),
      attentionRequired: attentionRequired(alerts: host.alerts),
      stillDown: stillDown(alerts: host.alerts),
      // `health` reads the supervisor's state, so the registry's health stream has to be
      // told when it moves: a tunnel reconnecting is the state the Connection row exists
      // to show.
      stateChanged: { [reporter = host.healthReporter] in
        await reporter.serviceHealthDidChange(Self.id)
      }
    )
  }

  private static func addressChanged(
    alerts: AlertCenter, publisher addressPublisher: ServerAddressPublisher,
    scoped: ScopedSettings
  ) -> @Sendable (String) async -> Void {
    let name = Self.manifest.name
    let identifier = Self.manifest.id.rawValue
    let everyAlert = ProxyAttentionAlerts.everyAlertPrefix(for: Self.manifest.id)
    let addressNotSavedKey = ProxyAttentionAlerts.Key.addressNotSaved.dedupeKey(
      for: Self.manifest.id)
    return { address in
      // An address answers every notice this method has raised, so all of them are
      // withdrawn rather than left to be read: a sign-in link that still shows after the
      // sign-in is an instruction to do it again, "has no auth token" beside a connected
      // tunnel is false, and "has stopped" has to go the moment clients can reach it.
      await alerts.dismiss(dedupeKeyPrefix: everyAlert)
      // The one place the published address is written and announced. Everything that
      // needs it (Firebase, the UI, server/info) reads it from settings; connected
      // clients hear `new-server` from the publisher, which announces only an address
      // that moved.
      //
      // Through the scope, which is what makes `server_address` on this method's
      // manifest a permission rather than a description, and which records the write as
      // this service: after a daemon crash this runs from a task no boundary set an
      // actor on, and the audit record of the new address would otherwise say nobody
      // published it.
      let saved = await addressPublisher.publish(address, through: scoped)
      guard saved else {
        // The tunnel is up and nobody will be told where. Clients keep the old
        // address; Firebase keeps the old address. That is an outage with no symptom
        // on this side, so it is raised, not logged.
        await alerts.raise(
          UserAlert(
            severity: .error,
            title: "Could not save the server address",
            body:
              "\(name) is running at \(address), but the address could not be written to "
              + "settings, so clients and Firebase will not learn it.",
            source: .service(identifier),
            dedupeKey: addressNotSavedKey
          )
        )
        return
      }
    }
  }

  private static func attentionRequired(
    alerts: AlertCenter
  ) -> @Sendable (ProxyAttention) async -> Void {
    let attentionPrefix = ProxyAttentionAlerts.dedupeKeyPrefix(for: Self.manifest.id)
    return { attention in
      // A step only a person can take: a sign-in link, a feature to switch on. The
      // same alert for every connection method, built from what the provider said;
      // the link, where there is one, is the action.
      var actions: [AlertAction] = []
      if let link = attention.link { actions.append(.openURL(link)) }
      actions.append(.openSettings(.settings))
      // One pending step at a time. The previous one is withdrawn rather than left
      // beside its successor: "sign in" followed by "enable certificates" means the
      // sign-in is done, and two notices would read as two things still to do.
      await alerts.dismiss(dedupeKeyPrefix: attentionPrefix)
      await alerts.raise(
        UserAlert(
          severity: .warning,
          title: attention.title,
          body: attention.body,
          source: .connection,
          actions: actions,
          dedupeKey: ProxyAttentionAlerts.Key.step(attention.key).dedupeKey(
            for: Self.manifest.id),
          // Re-raised by the provider whenever the step is still pending after a
          // restart, so the fresh notice replaces this one.
          isDurable: false
        )
      )
    }
  }

  private static func stillDown(alerts: AlertCenter) -> @Sendable (String) async -> Void {
    let name = Self.manifest.name
    let gaveUpKey = ProxyAttentionAlerts.Key.gaveUp.dedupeKey(for: Self.manifest.id)
    return { detail in
      // The ONE "has stopped" notice, whichever way the method went down: a provider
      // refusing, a tunnel that keeps dropping, a session restart that did not come
      // back. Every client is holding an address that resolves to nothing, and nothing
      // else on screen will say so: `health` is a state, not a summons.
      await alerts.raise(
        UserAlert(
          severity: .error,
          title: "\(name) has stopped",
          body: "\(detail) This server will keep trying every few minutes, and the "
            + "address comes back on its own when \(name) does.",
          source: .connection,
          actions: [.openSettings(.settings)],
          dedupeKey: gaveUpKey,
          // Whether the tunnel is down is re-established the moment it tries again.
          isDurable: false
        )
      )
    }
  }

  /// Only the selected connection method runs.
  ///
  /// The exclusive category expressed at runtime: all six are registered, and five decline
  /// here. That is `GatedService`'s existing meaning, so nothing new was needed for it.
  func canRun() async -> Bool {
    await scoped.valueOrDefault(Settings.connectionMethod) == Self.manifest.id.rawValue
  }

  /// What the method is handed to build its provider with.
  var proxyHost: ProxyHost<Method.Fields> {
    ProxyHost(
      scoped: scoped, alerts: alerts, logger: logger, tools: tools,
      daemonLedger: daemonLedger, manifest: Method.manifest
    )
  }

  /// Returns once the first attempt has come to something; every later attempt is the
  /// supervisor's.
  func start() async throws {
    await followTools()
    followNetwork()
    await supervisor.start { [weak self] in
      await self?.attempt()
        ?? .needsPerson(reason: .notStarted, awaitingTool: false)
    }
  }

  func stop() async {
    await networkWatch.stop()
    await toolWatch.stop()
    await supervisor.stop()
    program = nil
    awaiting = nil
    // Nothing this method said is still true once nothing is running. A method switched
    // away from, or a server shutting down, takes every notice it raised with it; a
    // restart that finds a condition still there raises a fresh one.
    await alerts.dismiss(
      dedupeKeyPrefix: ProxyAttentionAlerts.everyAlertPrefix(for: Self.manifest.id))
  }

  /// Builds one provider for the supervisor, recording what a later tool event is compared
  /// against.
  private func attempt() async -> TunnelAttempt {
    // Read BEFORE the provider is built, so a program replaced while it is being built is
    // seen as a change rather than taken as the one already running.
    program = await runningProgram()
    awaiting = nil
    let outcome = await Method.makeProvider(proxyHost)
    switch outcome.kind {
    case .ready(let provider):
      logger.info(
        "Connection method starting",
        metadata: ["connectionMethod": .string(Self.manifest.id.rawValue)])
      return .ready(provider)
    case .providerUnavailable(let reason, let detail):
      return .providerUnavailable(reason: .custom(reason), detail: detail)
    case .needsPerson(let reason, let wait):
      awaiting = wait
      // Looked for once more now that the refusal is recorded: a program that arrived
      // between the method's own look and this line produced its tool event before there
      // was anything waiting for it. The supervisor holds the arrival until this attempt
      // reports, and answers the refusal at once.
      if let wait, await isAvailable(wait.need) { await supervisor.toolArrived() }
      return .needsPerson(reason: .custom(reason), awaitingTool: wait != nil)
    }
  }

  // MARK: - The program

  /// Which program the method would be handed now: where it is and what version it says it
  /// is. Nil for a method that declares no program, and the path is nil when there is none.
  ///
  /// The path alone would miss a copy replaced where it stands, which is how Homebrew
  /// upgrades: the same path, a new version on the next scan. The version alone would miss a
  /// revert to a build whose version could not be read.
  private struct Program: Equatable {
    let path: String?
    let version: String?
  }

  private func runningProgram() async -> Program? {
    guard let toolID = Self.manifest.tools.first?.toolID,
      let status = await tools.status(of: toolID)
    else { return nil }
    let version: String? =
      switch status.origin {
      case .managed: status.state.installed?.version
      case .external: status.state.externalProbe?.version
      case .discovered: status.state.discovered?.version
      default: nil
      }
    return Program(path: status.executablePath, version: version)
  }

  /// Follows the tool manager for the life of the service, and turns what it reports into the
  /// supervisor's two tool events.
  ///
  /// **A missing program arriving starts the method.** The notice that refused the start
  /// promised it ("install it and the tunnel starts on its own"), and nothing else keeps that
  /// promise: an install writes none of the method's settings, so the restart an edit would
  /// bring never comes. Following the tool manager rather than the app's Install button covers
  /// every way a program arrives: the app, the API, a scan that finds a copy already on this
  /// Mac, and a binary the person points at.
  ///
  /// **A replaced program restarts the method on it**: an update, a revert, a copy the person
  /// chose, a newer copy a scan found. The tool page says "the tunnel restarts" before an
  /// update. Only a program that can be run counts: one that has gone leaves the daemon on the
  /// copy it already has, and the next start is the one that reports it missing.
  ///
  /// Subscribed BEFORE the first attempt looks for the program, so an install that finishes
  /// during the attempt is an event rather than something nobody hears. Asks only whether the
  /// MISSING thing has appeared, or whether the program really moved, so a tool event that
  /// answers neither (a progress tick, an unrelated preference) cannot start a loop. Both go
  /// to the supervisor, which acts on them in its own order: nothing here starts or stops a
  /// provider.
  private func followTools() async {
    guard let toolID = Self.manifest.tools.first?.toolID else { return }
    let updates = await tools.stream()
    toolWatch.run { [weak self] in
      for await moved in updates where moved.values.contains(where: { $0.toolID == toolID }) {
        guard !Task.isCancelled, let self else { return }
        await self.toolChanged()
      }
    }
  }

  private func toolChanged() async {
    if let wait = awaiting {
      guard await isAvailable(wait.need) else { return }
      awaiting = nil
      logger.info(
        "The program this connection method was missing is available; starting it",
        metadata: ["connectionMethod": .string(Self.manifest.id.rawValue)])
      // The notice said the program was missing, and it no longer is. Anything still wrong
      // is the next attempt's to say.
      await alerts.dismiss(dedupeKeyPrefix: wait.alertKey)
      await supervisor.toolArrived()
      return
    }
    guard let program, let now = await runningProgram(), now.path != nil, now != program
    else { return }
    // Reported once: the attempt it brings records the program afresh.
    self.program = nil
    await supervisor.programReplaced()
  }

  private func isAvailable(_ need: ProxyStart.ToolWait.Need) async -> Bool {
    guard let toolID = Self.manifest.tools.first?.toolID else { return false }
    switch need {
    case .executable:
      return await tools.executablePath(for: toolID) != nil
    case .companion(let name):
      return await tools.companionExecutablePath(for: toolID, named: name) != nil
    }
  }

  // MARK: - The network

  /// Hands the supervisor every settled network transition.
  ///
  /// A return is the supervisor's cue to try a method that is waiting to retry, now rather
  /// than at the end of its wait; a method connected or reconnecting is left alone, because
  /// restarting a tunnel that is up or already coming back would manufacture the outage it
  /// was meant to end. A change or a return also reaches the running provider, for the method
  /// whose address IS the network: a LAN address goes with a new DHCP lease or a move between
  /// networks, and the server would otherwise go on publishing one this Mac no longer has.
  /// Never a loss: there is no address to move to.
  private func followNetwork() {
    guard !networkWatch.isRunning else { return }
    networkWatch.run { [weak self] in
      guard let transitions = await self?.networkPath.transitions() else { return }
      for await transition in transitions {
        guard !Task.isCancelled else { return }
        await self?.networkSettled(transition)
      }
    }
  }

  /// One settled transition. Internal rather than private so a test can drive it without a
  /// monitor.
  func networkSettled(_ transition: NetworkTransition) async {
    guard transition.path.isSatisfied else { return }
    await supervisor.networkChanged()
    if transition.permitsRetry { await supervisor.networkReturned() }
  }

  /// Restarts on any watched change.
  ///
  /// A field the method stored itself never arrives here: the registry leaves a service's
  /// own writes out of what it routes to that service (`SettingsChange.excludingWrites(by:)`).
  func apply(_ change: SettingsChange) async throws -> ReloadAction {
    change.intersects(Self.watchedSettings) ? .restart : .none
  }

  /// Nothing: a returning network reaches the supervisor directly (`networkSettled`), which
  /// hastens a method waiting to retry and leaves one already reconnecting alone. A restart
  /// from `NetworkRecoveryService` would tear that reconnect down.
  var recovery: ServiceRecovery { get async { .none } }

  /// What the connection row shows, read from the supervisor's state. Display only: nothing
  /// restarts a method because of what this says.
  ///
  /// **Waiting on a PERSON is `.waiting(on: .person)`.** A sign-in to finish or a token to
  /// paste is not something a retry fixes, and it is not `.inactive`, which says the method is
  /// deliberately off: the person chose it, and it resumes the moment they act.
  ///
  /// **Down is `.failed`**, with the reason the method gave: the provider's own words when it
  /// refused, "could not connect" when its tunnel would not come up, "not connected" when it
  /// dropped. An attempt in flight keeps the reason of the one before it.
  ///
  /// A method that is not the selected one has no instance at all, so the registry answers for
  /// it, and a start still in flight is reported as `.starting` before this is ever asked.
  var health: ServiceHealth {
    get async {
      switch await supervisor.state {
      case .connected: .running
      case .pending(let reason), .waitingOnPerson(let reason, _):
        .waiting(reason: reason, on: .person)
      case .reconnecting(let failure), .providerDown(let failure):
        .failed(reason: failure.reason)
      case .connecting(let after):
        .failed(reason: after?.reason ?? .notConnected)
      case .stopped:
        .failed(reason: .notConnected)
      }
    }
  }
}

/// Where every alert a connection method raises is keyed.
///
/// One scheme, because the withdrawals depend on it: publishing an address and stopping
/// each withdraw EVERY notice the method raised, by the one prefix all of its keys share.
/// A key written by hand at its raise site falls outside that prefix, and its notice stays
/// in the drawer after the condition it describes has gone ("ngrok has no auth token"
/// beside a connected tunnel).
///
/// The parts are separated by `/`, which `ServiceIdentifier.isWellFormed` refuses, so one
/// method's prefix cannot match the keys of another whose identifier merely extends it.
///
/// Public because two sides agree on it: `ProxyService` raises and withdraws under it, and
/// the app filters the drawer by `dedupeKeyPrefix(for:)` and `refusalPrefix(for:)`, so a
/// sign-in link or a refused token is shown wherever the method is chosen or configured and
/// not only in the drawer, which setup's sheet covers.
package enum ProxyAttentionAlerts {

  /// One notice a connection method can raise.
  package enum Key: Sendable, Equatable {
    /// A start refused for something only a person can fix (`ProxyHost.needsAttention`,
    /// `ProxyHost.companionMissing`), named by the method's own check.
    case refusal(String)
    /// A step the running provider is waiting on a person for, named by the provider.
    case step(String)
    /// The method's program is not installed.
    case toolMissing
    /// The method has stayed down past its fast retries. Raised from one place, the
    /// supervisor's `TunnelReports.stillDown` report.
    case gaveUp
    /// The tunnel is up and its address could not be written to settings.
    case addressNotSaved

    package func dedupeKey(for service: ServiceIdentifier) -> AlertKey {
      let base = ProxyAttentionAlerts.everyAlertPrefix(for: service)
      return switch self {
      case .refusal(let check): .proxy(ProxyAttentionAlerts.refusalPrefix(for: service), check)
      case .step(let key): .proxy(ProxyAttentionAlerts.dedupeKeyPrefix(for: service), key)
      case .toolMissing: .proxy(base, "tool-missing")
      case .gaveUp: .proxy(base, "gave-up")
      case .addressNotSaved: .proxy(base, "address-not-saved")
      }
    }
  }

  /// Every notice one connection method raises: what an address published and a stop
  /// withdraw.
  package static func everyAlertPrefix(for service: ServiceIdentifier) -> AlertKey {
    .proxy(service.rawValue)
  }

  /// The steps a running method is waiting on a person for, and only those. One is
  /// withdrawn when the next arrives, and the app shows them on the method's page.
  package static func dedupeKeyPrefix(for service: ServiceIdentifier) -> AlertKey {
    .proxySteps(service.rawValue)
  }

  /// The starts this method refused for something only a person can fix. Theirs to answer as
  /// much as a step is, and the app shows them together.
  package static func refusalPrefix(for service: ServiceIdentifier) -> AlertKey {
    .proxyRefusals(service.rawValue)
  }
}
