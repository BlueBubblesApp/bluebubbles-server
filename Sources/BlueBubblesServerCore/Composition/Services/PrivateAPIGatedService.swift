//  PrivateAPIGatedService
//  The Private API as a registry service: inject, connect, forward helper events onto the bus.

import BBBuiltIns
import BBCore
import BBDiagnostics
import BBEvents
import BBFaceTime
import BBInterfaces
import BBPrivateAPI
import BBPrivateAPIContract
import BBSerialization
import BBServiceKit
import BBSettings
import Foundation
import Logging

actor PrivateAPIGatedService: Service, GatedService, ConfigurableService {
  static let manifest = BuiltInManifests.privateAPI
  static let restartPolicy = RestartPolicy.backoff(
    base: .seconds(5), max: .seconds(60), attempts: 5
  )
  /// After everything that does not need it. `start()` relaunches Messages and waits for the
  /// helper, up to `PrivateAPIRuntime.startDeadline`; services start one at a time, and in
  /// identifier order this one came before the socket, every tunnel and every sink, so a slow
  /// relaunch left clients unable to reach a server that was already listening.
  static let startPriority = StartPriority.late

  /// What this service touches, rather than the container that holds it.
  typealias Host = any ScopedSettingsProviding & AlertProviding & LoggerProviding & EventPublishing
    & FaceTimeProviding & HelperCoordinatorStopping & RuntimePublishing
    & HealthChangeReporting & InterfaceProviding & FindMyProviding
  /// What the FaceTime sweep needs: it cleans up and says what it did.
  typealias Sweeping = any FaceTimeProviding & LoggerProviding

  private let host: Host
  private let scoped: ScopedSettings
  private let events: EventBus
  private let logger: Logger
  /// Built in `start()` rather than `init`, because its configuration comes from settings
  /// and the initializer is synchronous. A runtime constructed here with `isEnabled: false`
  /// never opens a socket and never injects, so the helper has nothing to connect to and
  /// every Private API endpoint reports the helper as unavailable on a machine where it
  /// would work.
  private var runtime: PrivateAPIRuntime?
  /// Forwards helper events onto the event bus. Held so it stops with the service.
  private let pump = OwnedTask()
  /// Where the client and the runtime are handed to the container, and taken back on stop.
  private let published: PublishedSlot<PrivateAPIPublication>

  init(host: Host) {
    self.host = host
    self.scoped = host.scopedSettings(for: Self.manifest)
    self.events = host.events
    self.logger = host.logger
    self.published = PublishedSlot(.privateAPI, in: host)
  }

  /// The translator over this server: the setting, chat.db's handles and the FindMy cache.
  /// One per start, so the calls it remembers as announced go with the runtime they came
  /// from.
  private func makeTranslator() -> HelperEventTranslator {
    let scoped = self.scoped
    let handles: any InterfaceProviding = host
    let findMy: any FindMyProviding = host
    return HelperEventTranslator(
      lookups: HelperEventTranslator.Lookups(
        faceTimeCallingEnabled: {
          await scoped.valueOrDefault(Settings.faceTimeIncomingHandoff)
        },
        serializedHandle: { address in
          // `try?`: a handle that cannot be read is the reference's `null`, which is what
          // this field carries for an address chat.db has never seen.
          guard let interfaces = await handles.interfaces(),
            let found = try? await interfaces.handle.find(address: address)
          else { return nil }
          return interfaces.handle.serialize(found)
        },
        recordFindMy: { friend in
          let interface = await findMy.findMyInterface()
          guard let recorded = await interface.record(friend) else { return nil }
          return (recorded, name: await interface.contactName(for: recorded.handle))
        }))
  }

  /// Declining is a normal state, not a failure.
  /// Runs when EITHER helper is wanted.
  ///
  /// The two are independent: different dylibs, injected into different apps, connecting to
  /// different sockets. They share only this transport, so FaceTime does not need the
  /// Messages Private API switched on. (One soft link remains: the FaceTime call pre-flight
  /// asks the MESSAGES helper whether an address is FaceTime-capable, and without it that
  /// check simply cannot answer: an unverifiable address is allowed through rather than
  /// refused. See `requireFaceTimeCapable`.)
  func canRun() async -> Bool {
    let messages = await scoped.valueOrDefault(Settings.enablePrivateAPI)
    let faceTime = await scoped.valueOrDefault(Settings.enableFaceTimePrivateAPI)
    return messages || faceTime
  }

  /// The helpers whose own switch is on. What the published client may be
  /// used for: see `AppContext.privateAPIClient()`, which hands the Messages roles nothing
  /// unless the Messages helper is in this set.
  ///
  /// Read from the switches, not from the configuration's dylib paths: a switched-on helper
  /// with no dylib to inject is listening-only, and a helper installed some other way still
  /// serves it.
  ///
  /// Read the way `canRun` reads them, so the gate and this set cannot disagree.
  private func enabledHelpers() async -> Set<HelperHost> {
    var helpers: Set<HelperHost> = []
    if await scoped.valueOrDefault(Settings.enablePrivateAPI) {
      helpers.insert(.messages)
    }
    if await scoped.valueOrDefault(Settings.enableFaceTimePrivateAPI) {
      helpers.insert(.faceTime)
    }
    return helpers
  }

  /// Says so when a release build was handed a helper flag it will not use.
  private func warnOfIgnoredHelperFlags() {
    let given = HelperOverride.paths(in: CommandLine.arguments)
    guard Self.ignoresHelperOverride(given, acceptsOverride: HelperOverride.isHonored)
    else { return }
    logger.warning(
      "A helper flag was given and ignored: a release build injects only the helper in its bundle")
  }

  /// The injection configuration, read fresh from the settings store.
  ///
  /// Factored out of `start()` so `apply(_:)` can rebuild it without restarting the service:
  /// see the note there on why a FaceTime setting must not relaunch Messages.
  private func makeConfiguration() async throws -> PrivateAPIConfiguration {
    let scoped = self.scoped
    // Read here rather than in the helper: the helper is inside FaceTime's sandbox and
    // cannot reach the settings store. It arrives through the injection environment.
    let idleCameraOff = try await scoped.get(Settings.faceTimeIdleCameraOff)
    warnOfIgnoredHelperFlags()
    var injections: [HelperHost: HelperInjection] = [:]
    if try await scoped.get(Settings.enablePrivateAPI),
      let path = Self.resolveHelperPath(for: .messages)
    {
      injections[.messages] = HelperInjection(
        dylibPath: path,
        environment: HelperHost.messages.injectionEnvironment(faceTimeIdleCameraOff: idleCameraOff))
    }
    // Injected AT STARTUP when the FaceTime toggle is on, alongside Messages. Injection
    // quits and relaunches the app, so doing it lazily (on the first client call to a
    // FaceTime route) would restart FaceTime.app underneath someone mid-request and fail
    // that call. Both helpers come up with the server, so every Private API route works
    // from the first request.
    if try await scoped.get(Settings.enableFaceTimePrivateAPI),
      let path = Self.resolveHelperPath(for: .faceTime)
    {
      injections[.faceTime] = HelperInjection(
        dylibPath: path,
        environment: HelperHost.faceTime.injectionEnvironment(faceTimeIdleCameraOff: idleCameraOff))
    }
    return PrivateAPIConfiguration(
      isEnabled: true,
      injections: injections,
      injectionPolicy: .legacy,
      // Validated against Messages.app's own signature. The peer on this socket IS
      // Messages (the helper runs inside it) so this is what stops any other local
      // process from driving the Private API.
      peerRequirement: nil
    )
  }

  func start() async throws {
    let configuration = try await makeConfiguration()

    let runtime = PrivateAPIRuntime(
      configuration: configuration,
      // Coalesced: injection retries, and a failing retry loop would otherwise produce one
      // alert per attempt.
      alerts: AlertCenterReporter(
        center: host.alerts, source: .privateAPI, dedupeKey: .privateAPIInjection
      ).raise,
      // Its own label, not the host's root logger: the runtime hands this to the socket
      // transport and the client too, and a request/reply line is filtered by subsystem.
      logger: Logger(label: "bluebubbles.privateapi")
    )
    self.runtime = runtime

    // Attached BEFORE start: injection quits and relaunches Messages and can take tens
    // of seconds, and the interfaces should hold the client for that whole time rather
    // than reporting "no Private API" until it finishes.
    await published.publish(
      PrivateAPIPublication(
        client: runtime.client, runtime: runtime, enabledHelpers: await enabledHelpers()))
    // Published, so anyone following the runtime's state can start now: during
    // injection, which is when the state is worth watching.
    await host.serviceHealthDidChange(Self.id)

    // Helper events onto the bus.
    //
    // The decoder turns typing, FindMy, alias-removal and FaceTime notifications into
    // `PrivateAPIEvent`s, and nothing forwarded them: the only consumer of the stream
    // matched `helperRegistered` and discarded the rest. So a whole family of
    // client-visible events was decoded correctly and thrown away: typing indicators in
    // particular are the most visible thing the Private API provides.
    //
    // SUBSCRIBED BEFORE `runtime.start()`, and the order is load-bearing. Injection happens
    // inside that call, and both helpers register while it runs. A subscription taken after
    // it returns misses those registrations on every cold start, which silently disabled
    // the FaceTime link sweep below, and with it the `facetime_link_ttl_hours` setting,
    // because registration is the only trigger that sweep has. It survived review because
    // it is invisible after startup: a FaceTime restart later re-registers and does sweep.
    let client = await runtime.client
    let events = self.events
    let logger = self.logger
    let cleanupContext: Sweeping = host
    let scoped = self.scoped
    let healthHost: any HealthChangeReporting = host
    let translator = makeTranslator()
    pump.run {
      for await event in client.events {
        // `health` reads whether a helper is connected, so the registry's stream is told
        // at both edges.
        switch event {
        case .helperRegistered, .helperDisconnected, .helperRefused:
          await healthHost.serviceHealthDidChange(Self.id)
        default: break
        }
        // The FaceTime helper registering is the ONLY moment stray links can be
        // cleared: invalidation needs link objects, and the list that holds them is
        // populated at FaceTime's process start and never refreshed (the delegate that
        // would refresh it crashes FaceTime.app). So the sweep rides on registration
        // rather than a timer: a timer would find nothing, every time.
        if case .helperRegistered(.faceTime, _, _) = event {
          await Self.sweepFaceTime(
            context: cleanupContext,
            linkTTLHours: await scoped.valueOrDefault(Settings.faceTimeLinkTTLHours))
        }
        guard let announcement = await translator.translate(event) else { continue }
        let server = announcement.event
        // Typing is per keystroke burst and would drown the rest at debug. The key is a
        // chat GUID, a call UUID or a FindMy handle, an address, so it is redacted.
        logger.log(
          level: server.name == .typingIndicator ? .trace : .debug,
          "Announcing helper event",
          metadata: [
            "event": .string(server.name.rawValue),
            "key": .string(
              announcement.rateLimitKey.map { Redaction.identifiers(in: $0) } ?? "-"),
          ])
        await events.emit(server, rateLimitKey: announcement.rateLimitKey)
      }
      logger.debug("Private API event pump stopped")
    }

    // `PrivateAPIRuntime.start` BINDS THE TRANSPORT before it injects, and the pump and the
    // published client are attached above, so a throw here leaves all three behind. The
    // registry stops a service whose start threw before it retries or gives up
    // (`Service.start()`), and `stop()` takes down exactly these; a retry that ran on top of
    // them leaked a bound socket per attempt.
    try await runtime.start()
  }

  func stop() async {
    // The hand-off watchers and any pending app restart poll the helper that is about to go
    // away. Stopped here because this service is the helper's lifecycle; only the ones that
    // were built, so a stop builds nothing.
    await host.stopHelperCoordinators()
    // Withdrawn BEFORE the runtime is torn down, and both halves together. Clearing them
    // separately either side of `stop()` left the client published against a runtime that
    // was already gone.
    await published.withdraw()
    await self.runtime?.stop()
    self.runtime = nil
    // LAST, and that is the only bound the wait has. The pump can be parked in the FaceTime
    // sweep on a helper request, which nothing but the runtime's stop fails: waited for any
    // earlier, a stop sat out the request's timeout. Stopping the runtime also finishes the
    // event stream, so by here the pump is returning on its own.
    await pump.stop()
  }

  /// The automatic sweep: expired server-created links, plus any call the Mac is stuck in.
  ///
  /// Deliberately quiet. This runs on every registration and the common case is that there
  /// is nothing to do, so only actual work is worth a line.
  private static func sweepFaceTime(context: Sweeping, linkTTLHours: Int) async {
    let result = await context.faceTime().cleanUp(.expired(linkTTLHours: linkTTLHours))
    guard !result.links.isEmpty || !result.calls.isEmpty else { return }
    context.logger.info(
      "FaceTime cleanup on helper registration",
      metadata: [
        "links": .stringConvertible(result.links.count),
        "calls": .stringConvertible(result.calls.count),
      ])
  }

  /// Settings that belong to the MESSAGES helper. FindMy rides in that helper too: its
  /// bridge is `Helper/BlueBubblesHelper/FindMyBridge.swift`, not a third dylib, so a FindMy
  /// setting added here re-injects Messages and leaves FaceTime running.
  static let messagesKeys: Set<String> = [Settings.enablePrivateAPI.key]

  /// Settings that belong to the FACETIME helper.
  static let faceTimeKeys: Set<String> = [
    Settings.enableFaceTimePrivateAPI.key, Settings.faceTimeIdleCameraOff.key,
  ]

  /// Re-injects ONLY the helper whose settings changed.
  ///
  /// **The two helpers are independent and must be restarted independently.** They are
  /// separate dylibs in separate apps on separate sockets, and this service owns both only
  /// because they share a transport. Returning `.restart` for any change would make the
  /// registry stop and start the whole service, which re-injects BOTH, so toggling
  /// "Turn the camera off in the background" would quit and relaunch the user's
  /// Messages.app, for a setting that has nothing to do with Messages. Injection is not a
  /// cheap operation to inflict by accident: it terminates somebody's app.
  ///
  /// `.reconfigure` is the honest answer (the change IS absorbed here) and the registry
  /// then leaves the service alone.
  ///
  /// The one case that still restarts is both helpers going away, because that is not a
  /// reconfiguration: the service's own gate (`canRun`) no longer passes, and only a restart
  /// makes the registry re-evaluate it and record the service as inactive.
  func apply(_ change: SettingsChange) async throws -> ReloadAction {
    guard let runtime else { return .none }
    let messages = change.intersects(Self.messagesKeys)
    let faceTime = change.intersects(Self.faceTimeKeys)
    guard messages || faceTime else { return .none }

    let updated = try await makeConfiguration()
    // Check `canRun()` rather than `updated.injections`: a listening-only install (enabled
    // with no bundled dylib) has empty `injections` while still running, and toggling one
    // helper switch must not restart the whole service.
    guard await canRun() else { return .restart }
    await runtime.reconfigure(updated)
    // Republished FIRST, so a Messages switch turned off stops the Messages routes and the
    // send-backend choice from using a helper that is still injected, and one turned on is
    // usable as soon as its helper registers.
    await published.publish(
      PrivateAPIPublication(
        client: await runtime.client, runtime: runtime, enabledHelpers: await enabledHelpers()))

    // Turning one OFF stops managing that app rather than re-injecting it. The app keeps
    // running with the helper it already loaded until something relaunches it, and the
    // OTHER app is not disturbed.
    for (host, changed) in [(HelperHost.messages, messages), (.faceTime, faceTime)] where changed {
      if updated.injections[host] == nil {
        await runtime.stopInjecting(host)
      } else {
        // `try?`: a failed re-injection is raised as an alert by the runtime itself.
        _ = try? await runtime.reinject(host)
      }
    }
    await host.serviceHealthDidChange(Self.id)
    return .reconfigure
  }

  var health: ServiceHealth {
    get async {
      guard let runtime else {
        return .degraded(reason: .notStarted)
      }
      // Every helper whose switch is on, each asked separately: one helper being there says
      // nothing about the other.
      for host in await enabledHelpers().sorted() where await !runtime.isConnected(to: host) {
        return .degraded(reason: "the \(host.displayName) helper is not connected")
      }
      return .running
    }
  }

  /// Where the dylib is: the copy in the bundle, or in a debug build the path its launch
  /// flag names.
  static func resolveHelperPath(for host: HelperHost) -> String? {
    let bundled = bundledHelperPath(named: host.helperLibraryName)
    // A release build does not read the flags at all, so nothing on its command line can
    // reach the injector.
    guard HelperOverride.isHonored else { return bundled }
    return helperPath(
      override: HelperOverride.paths(in: CommandLine.arguments)[host], bundled: bundled,
      acceptsOverride: true)
  }

  /// The decision alone, so a release build's answer can be pinned from a debug test run.
  static func helperPath(override: String?, bundled: String?, acceptsOverride: Bool) -> String? {
    if acceptsOverride, let override { return override }
    return bundled
  }

  /// Whether a release build was handed a helper flag it is ignoring, which it says rather
  /// than starting as though the flag had applied.
  static func ignoresHelperOverride(_ given: [HelperHost: String], acceptsOverride: Bool) -> Bool {
    !acceptsOverride && !given.isEmpty
  }

  /// The helper this process shipped with.
  ///
  /// Nil means "listen, but do not manage injection": a helper installed some other way
  /// still connects. That is a supported configuration, not a failure.
  private static func bundledHelperPath(named name: String) -> String? {
    if let resource = Bundle.main.url(forResource: name, withExtension: "dylib") {
      return resource.path
    }
    return bundledHelperPath(
      named: name, mainBundle: Bundle.main.bundleURL,
      exists: { FileManager.default.fileExists(atPath: $0) })
  }

  /// The helper in the bundle at `mainBundle`, or in the app that bundle is nested in.
  ///
  /// The second place is what a headless server needs. The command-line program is a bundle
  /// of its own inside the app's `Contents/Helpers`, and the helpers are in the APP's
  /// `Contents/Frameworks`. Looking only in the program's own bundle finds nothing, so a
  /// server started from the command line listens for a helper it never injects, and every
  /// Private API route stays unavailable with nothing wrong in the log.
  static func bundledHelperPath(
    named name: String, mainBundle: URL, exists: (String) -> Bool
  ) -> String? {
    let relative = "Contents/Frameworks/\(name).dylib"
    let own = mainBundle.appendingPathComponent(relative).path
    if exists(own) { return own }

    // `<App>.app/Contents/Helpers/<program>.app`: the app is three levels up.
    let helpers = mainBundle.deletingLastPathComponent()
    guard helpers.lastPathComponent == "Helpers" else { return nil }
    let enclosing = helpers.deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(relative).path
    return exists(enclosing) ? enclosing : nil
  }
}
