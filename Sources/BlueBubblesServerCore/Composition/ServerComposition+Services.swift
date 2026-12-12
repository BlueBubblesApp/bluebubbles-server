//  ServerComposition+Services
//  The registry, every built-in service, and settings propagation.
//
//  The list of services is the one list here, and it is not an order: start order is
//  derived from each manifest's dependencies and stop order is its reverse, so a service
//  is added by registering it, never by placing it.

import BBAuth
import BBBuiltIns
import BBCore
import BBDiagnostics
import BBHTTPAPI
import BBServiceKit
import BBSettings
import BBSystem

extension ServerComposition {

  // MARK: - Registry

  static func makeRegistry(
    context: AppContext, shared: SharedServices, settings: SettingsStore
  ) async -> ServiceRegistry<AppContext> {
    let alerts = shared.alerts
    return ServiceRegistry(
      host: context,
      permissionCheck: permissionGate(
        check: await shared.permissions.permissionCheck(),
        openReadPath: { await context.openReadPathIfNeeded() }
      ),
      permissionTitle: { PermissionsService.title(for: $0) },
      // What the Integrations screen's switches actually DO: a write to `disabled_services`
      // reaches the registry here, so a webhook endpoint stops receiving events when it is
      // switched off rather than only losing its "enabled" tag.
      enablementCheck: { [settings] id in
        await ServiceEnablement.isEnabled(id, settings: settings)
      },
      enablementSettings: [Settings.disabledServices.key],
      onAlert: { id, error in
        await alerts.raise(
          UserAlert(
            severity: .error,
            // The manifest's name: this is read by a person, and an identifier is not a thing
            // they can go and look for on the Integrations page.
            title: "\(BuiltInManifests.all.first { $0.id == id }?.name ?? id.rawValue) "
              + "stopped working",
            body: DiagnosticText.sentence(for: error),
            source: .services,
            dedupeKey: .service(id.rawValue),
            // A live condition: on the next start the service either comes up or fails
            // again and says so, so the stale one must not greet the user as current.
            isDurable: false
          )
        )
      }
    )
  }

  /// What the registry asks before it starts a service that declares a required permission.
  ///
  /// **Full Disk Access granted and `chat.db` open are made one step here**, because they are
  /// one fact to a service and the gate is the last thing before its instance is made. A server
  /// that started without the grant has no read path, so a gate that answered yes alone would
  /// send each service on to throw "chat.db is not readable", retry and alert, with a grant that
  /// had worked. Every way a service is started passes through it: a grant, a settings write, a
  /// Try Again button, a restart of the services, and each retry under a restart policy.
  ///
  /// The open failing still answers yes. The permission IS granted, so the sentence the service
  /// throws is the true one, and the alert it raises is how somebody hears about a database that
  /// will not open for some other reason.
  static func permissionGate(
    check: @escaping @Sendable (PermissionID) async -> Bool,
    openReadPath: @escaping @Sendable () async -> Void
  ) -> @Sendable (PermissionID) async -> Bool {
    { id in
      let granted = await check(id)
      if granted, id == .fullDiskAccess { await openReadPath() }
      return granted
    }
  }

  /// Every service, registered. Order is DERIVED from each service's declared
  /// dependencies, not from the order they appear here.
  /// - Parameters:
  ///   - handlers: the route controllers the HTTP service mounts. Required, with no empty
  ///     default: a listener handed none answers every route with a 404.
  ///   - refusing: services the manifest validator rejected. They are not registered at
  ///     all, rather than registered and gated: a service the registry does not know about
  ///     cannot be started by a settings change, a dependency, or a supervised retry. This
  ///     is the half that was missing, which made the validator advisory.
  static func registerServices(
    in registry: ServiceRegistry<AppContext>,
    handlers: HandlerRegistry,
    refusing: Set<ServiceIdentifier> = []
  ) async {
    /// Registers unless the validator refused this service.
    ///
    /// Takes the projection the registry takes, rather than constraining `S.Host` to
    /// `AppContext`: services declare narrow hosts on purpose, and the conversion is only
    /// checkable where the concrete types are, which is the call site.
    func register<S: Service>(
      _ type: S.Type,
      from project: @escaping @Sendable (AppContext) -> S.Host
    ) async {
      guard !refusing.contains(S.manifest.id) else { return }
      await registry.register(type, from: project)
    }
    await register(PermissionsMonitorService.self) { $0 }
    await register(ContactsService.self) { $0 }
    await register(ChangeDetectionService.self) { $0 }
    // Beside the watcher because they read the same database, and independent of it because
    // they share nothing else: no cursor, no ordering, and deliberately no dependency, so a
    // watcher restart cannot discard a backfill in progress.
    await register(MessageSearchIndexService.self) { $0 }
    await register(HTTPService.self) { HTTPServiceHost($0, handlers: handlers) }
    await register(SocketService.self) { SocketServiceHost($0) }
    await register(PrivateAPIGatedService.self) { $0 }
    await register(PushDeliveryService.self) { PushDeliveryServiceHost($0) }
    await register(WebhookDeliveryService.self) { WebhookDeliveryServiceHost($0) }
    await register(NtfyDeliveryService.self) { $0 }
    await register(ScheduledMessageService.self) { $0 }
    // Six connection methods, one exclusive category: all register, and `canRun` lets
    // exactly the selected one through. This is what makes a third-party tunnel possible:
    // it joins a category rather than adding a case to an enum.
    await register(ProxyService<LANMethod>.self) { ProxyServiceHost($0) }
    await register(ProxyService<DynamicDNSMethod>.self) { ProxyServiceHost($0) }
    await register(ProxyService<NgrokMethod>.self) { ProxyServiceHost($0) }
    await register(ProxyService<CloudflareMethod>.self) { ProxyServiceHost($0) }
    await register(ProxyService<ZrokMethod>.self) { ProxyServiceHost($0) }
    await register(ProxyService<TailscaleMethod>.self) { ProxyServiceHost($0) }
    await register(SleepPreventionService.self) { $0 }
    await register(LaunchAtLoginService.self) { $0 }
    await register(ToolUpdateService.self) { ToolUpdateServiceHost($0) }
    await register(LicenseService.self) { LicenseServiceHost($0) }
    await register(NetworkPathService.self) { NetworkPathServiceHost($0) }
    await register(NetworkRecoveryService.self) { NetworkRecoveryServiceHost($0) }
    await register(AuditLogService.self) { AuditLogServiceHost($0) }
    await register(MCPService.self) { MCPServiceHost($0) }
  }

  // MARK: - Settings propagation

  static func makePropagation(
    settings: SettingsStore,
    registry: ServiceRegistry<AppContext>,
    shared: SharedServices,
    passwordDigests: PasswordDigestCache
  ) -> SettingsPropagation {
    let alerts = shared.alerts
    return SettingsPropagation(
      settings: settings, registry: registry, accessControl: shared.accessControl,
      // Saved, not yet in effect, and one click from being in effect. Deduplicated
      // on a fixed key so toggling one of these repeatedly leaves one standing
      // notice rather than a pile of identical ones.
      onRestartRequired: { [alerts] keys in
        let names = keys.map(Settings.label(forKey:)).sorted()
          .joined(separator: ", ")
        await alerts.raise(
          UserAlert(
            severity: .info,
            title: "Restart the server to apply this",
            body: "\(names) is saved, but the server reads it while starting "
              + "up. Restarting applies it; connected clients reconnect on "
              + "their own.",
            source: .settingsAlerts,
            actions: [.restartServer],
            dedupeKey: .structuralSettingChanged,
            // Restarting is exactly what clears this, so it must never survive one.
            isDurable: false
          )
        )
      },
      passwordDigests: passwordDigests
    )
  }
}
