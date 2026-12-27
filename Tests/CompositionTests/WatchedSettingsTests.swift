//  WatchedSettingsTests
//  A service's declared settings have to be real, and services that read settings have to
//  declare them.
//
//  `watchedSettings` is already a per-service declaration of which settings matter: it is
//  just not checked against anything. Two live bugs came out of comparing it to what each
//  service actually reads:
//
//    - The proxy service (then ProxyTunnelService) watched `zrok_token`, which NOTHING
//      reads, and did not watch `zrok_reserved_token`, which is what actually builds the
//      provider. Changing the
//      reserved share restarted nothing and silently did not apply until relaunch; changing
//      the account token restarted the tunnel for no reason. The declaration was inverted.
//    - `ChangeDetectionService` was not `ConfigurableService` at all, so `db_poll_interval`
//      was inert: a user lowering it for faster delivery saw nothing until relaunch.
//
//  Both are the same failure: a setting that appears in the UI, saves successfully, and does
//  nothing. Swift cannot introspect which settings a method reads, so the read side stays a
//  review question; what IS checkable is that every declared key exists, and that a service
//  claiming to be configurable actually names something.
//
//  See `docs/agents/architecture.md`.

import BBServiceKit
import BBSettings
import Foundation
import Testing

@testable import BBBuiltIns
@testable import BBHandlers
@testable import BBInterfaces
@testable import BlueBubblesServerCore

@Suite("Watched settings")
struct WatchedSettingsTests {

  /// Every configurable service, named explicitly.
  ///
  /// A list rather than reflection because Swift has no way to enumerate conformers, and a
  /// service missing from here is a service nobody checks, so adding one is a deliberate
  /// act, the same way registering it with the registry is.
  static let configurable: [(name: String, manifest: ServiceManifest, watched: Set<String>)] = [
    ("HTTPService", HTTPService.manifest, HTTPService.watchedSettings),
    ("SocketService", SocketService.manifest, SocketService.watchedSettings),
    (
      "PrivateAPIGatedService", PrivateAPIGatedService.manifest,
      PrivateAPIGatedService.watchedSettings
    ),
    ("PushDeliveryService", PushDeliveryService.manifest, PushDeliveryService.watchedSettings),
    // `WebhookDeliveryService` is deliberately NOT here: it is not a `ConfigurableService`,
    // and ntfy's settings belong to ntfy's own service. What a webhook is lives in the
    // `webhook` table, and the sink reads
    // its targets per event, so a registration added over the API is delivered to with no
    // restart at all.
    ("NtfyDeliveryService", NtfyDeliveryService.manifest, NtfyDeliveryService.watchedSettings),
    ("LicenseService", LicenseService.manifest, LicenseService.watchedSettings),
    ("ProxyService<LANMethod>", LANMethod.manifest, ProxyService<LANMethod>.watchedSettings),
    (
      "ProxyService<DynamicDNSMethod>", DynamicDNSMethod.manifest,
      ProxyService<DynamicDNSMethod>.watchedSettings
    ),
    ("ProxyService<NgrokMethod>", NgrokMethod.manifest, ProxyService<NgrokMethod>.watchedSettings),
    (
      "ProxyService<CloudflareMethod>", CloudflareMethod.manifest,
      ProxyService<CloudflareMethod>.watchedSettings
    ),
    ("ProxyService<ZrokMethod>", ZrokMethod.manifest, ProxyService<ZrokMethod>.watchedSettings),
    (
      "ProxyService<TailscaleMethod>", TailscaleMethod.manifest,
      ProxyService<TailscaleMethod>.watchedSettings
    ),
    (
      "SleepPreventionService", SleepPreventionService.manifest,
      SleepPreventionService.watchedSettings
    ),
    ("LaunchAtLoginService", LaunchAtLoginService.manifest, LaunchAtLoginService.watchedSettings),
    ("ToolUpdateService", ToolUpdateService.manifest, ToolUpdateService.watchedSettings),
    (
      "ChangeDetectionService", ChangeDetectionService.manifest,
      ChangeDetectionService.watchedSettings
    ),
    ("AuditLogService", AuditLogService.manifest, AuditLogService.watchedSettings),
    (
      "MessageSearchIndexService", MessageSearchIndexService.manifest,
      MessageSearchIndexService.watchedSettings
    ),
  ]

  /// THE rule. A service's watch list defaults to what its manifest declares it reads and
  /// owns, and a service may only ADD to that. So the declared set is always a subset of the
  /// watched set: a hand-written list that dropped a declared read would fail here.
  @Test("Every configurable service watches at least what its manifest declares")
  func watchedCoversDeclared() {
    for service in Self.configurable {
      let declared = service.manifest.watchedSettingKeys
      let missing = declared.subtracting(service.watched).sorted()
      #expect(
        declared.isSubset(of: service.watched),
        "\(service.name) declares \(missing) and does not watch them"
      )
    }
  }

  /// The one exemption in the rule, checked: a key the manifest says the service WRITES is
  /// not watched, or the service would restart on its own writes. Every connection method
  /// writes `server_address`; none may watch it.
  @Test("A service never watches a key its manifest says it writes")
  func writtenKeysAreNotWatched() {
    for service in Self.configurable {
      for entitlement in service.manifest.entitlements {
        guard case .writeSettings(let written) = entitlement else { continue }
        let overlap = written.intersection(service.watched).sorted()
        #expect(
          written.isDisjoint(with: service.watched),
          "\(service.name) watches \(overlap), which it writes"
        )
      }
    }
  }

  @Test("Every watched key is a real setting")
  func watchedKeysExist() {
    // A typo here is silent in both directions: the change never routes, and nothing
    // reports an unknown key.
    //
    // A key is real if the CORE registry declares it or a service's MANIFEST does. Those
    // are the two places settings come from now, and a namespaced key belongs to exactly
    // one service by construction, which is what makes the second list checkable rather
    // than an escape hatch.
    let manifestKeys = Set(
      BuiltInManifests.all.flatMap { manifest in
        manifest.fields.map { manifest.storageKey(for: $0.key) }
      }
    )
    for service in Self.configurable {
      for key in service.watched {
        #expect(
          Settings.allKeys.contains(key) || manifestKeys.contains(key),
          "\(service.name) watches '\(key)', which no registry or manifest declares"
        )
      }
    }
  }

  @Test("A configurable service watches at least one setting")
  func configurableServicesWatchSomething() {
    // Declaring `ConfigurableService` and watching nothing is a service that can never be
    // reconfigured, which is almost certainly a mistake rather than a decision.
    for service in Self.configurable {
      #expect(!service.watched.isEmpty, "\(service.name) is configurable but watches nothing")
    }
  }

  @Test("A connection method watches its own namespace, derived not hand-listed")
  func proxyWatchesItsOwnFields() {
    // The zrok bug is now unrepresentable. `watchedSettings` is COMPUTED from the fields
    // the manifest declares, so watching `zrok_token` while reading `zrok_reserved_token`
    // cannot happen: there is only one list and both come from it.
    let watched = ProxyService<ZrokMethod>.watchedSettings
    for field in BuiltInManifests.zrok.fields {
      #expect(
        watched.contains(BuiltInManifests.zrok.storageKey(for: field.key)),
        "zrok declares '\(field.key)' but does not watch it"
      )
    }
    // And the selection itself, so switching connection method restarts it.
    #expect(watched.contains("connection_method"))
  }

  @Test("Settings that no service watches are deliberate, not forgotten")
  func unwatchedSettingsAreAccountedFor() {
    // Not every setting belongs to a service: some are read per request, some are pure
    // UI, some are bookkeeping. This asserts the REMAINDER is a known list, so a new
    // setting that nothing reacts to shows up here rather than being quietly inert.
    let watched = Self.configurable.reduce(into: Set<String>()) { $0.formUnion($1.watched) }

    // Applied by `SettingsPropagation` rather than by a service, because the object they
    // configure is shared and belongs to none of them.
    let unowned = SettingsPropagation.unownedKeys.union([Settings.serverAddress.key])

    let unaccounted = Set(Settings.allKeys)
      .subtracting(watched)
      .subtracting(unowned)
      // Read once while the composition is ASSEMBLED: the route table, the codec
      // negotiator, the feature flags that decide which route groups mount. Nothing
      // watches them because a service restart would not apply them; they raise the
      // restart notice instead. Subtracted from the source rather than transcribed,
      // so a new structural key does not need a second edit here.
      .subtracting(SettingsPropagation.structuralKeys)
      // Rows the Electron server had and this one never reads. Declared to migrate and
      // to stay reserved; see `Settings.Legacy`.
      .subtracting(Settings.Legacy.all.map(\.key))
      .subtracting(Self.readPerUseOrUIOnly)
      // Owed, not intended. See the set's own comment.
      .subtracting(Self.declaredAheadOfItsService)

    #expect(
      unaccounted.isEmpty,
      """
      these settings are watched by nothing and are not on the known list; either a \
      service should react to them, or they belong in `readPerUseOrUIOnly` with a \
      reason: \(unaccounted.sorted())
      """
    )
  }

  /// The debt above is meant to be paid, so its size is asserted rather than left to notice.
  ///
  /// This does not fail while something is owed — that would block the step that incurs it.
  /// It fails when the debt GROWS, because two entries is a habit where one is a handover.
  @Test("Nothing new is declared ahead of the service that should watch it")
  func declaredAheadOfServiceDoesNotGrow() {
    // Empty, and it got there the way the set's comment says entries leave it:
    // `search_index_enabled` was recorded here while the switch existed and the indexer did
    // not, and `MessageSearchIndexService` now watches it.
    #expect(
      Self.declaredAheadOfItsService.count <= 1,
      """
      more than one setting is declared with nothing watching it: \
      \(Self.declaredAheadOfItsService.sorted()). Each is a switch a user can move with \
      nothing listening. Wire one up before adding another.
      """)
    // Every entry must still be a real key, or it is silencing nothing and hiding that.
    for key in Self.declaredAheadOfItsService {
      #expect(Settings.allKeys.contains(key), "\(key) is not a declared setting")
    }
  }

  /// Every place one service watches a key another service writes, each with how the loop
  /// is broken.
  ///
  /// `ServiceManifest.watchedSettingKeys` subtracts what a service writes itself, which
  /// breaks a one-hop loop only. A service watching a key that ANOTHER service publishes
  /// restarts whenever that service writes it, and if the writer restarts in turn the two
  /// spin: an unconditional restart on `server_address` respawned cloudflared twenty times a
  /// second. So every such triple is listed here with the decision that stops it, and a new
  /// one fails until somebody makes that decision. Keyed `watcher | key | writer`.
  static let crossServiceWatches: [String: String] = [
    "app.bluebubbles.core.http | server_address | app.bluebubbles.proxy.cloudflare": httpLive,
    "app.bluebubbles.core.http | server_address | app.bluebubbles.proxy.dynamic-dns": httpLive,
    "app.bluebubbles.core.http | server_address | app.bluebubbles.proxy.lan": httpLive,
    "app.bluebubbles.core.http | server_address | app.bluebubbles.proxy.ngrok": httpLive,
    "app.bluebubbles.core.http | server_address | app.bluebubbles.proxy.tailscale": httpLive,
    "app.bluebubbles.core.http | server_address | app.bluebubbles.proxy.zrok": httpLive,
    "app.bluebubbles.sink.push | server_address | app.bluebubbles.proxy.cloudflare": pushPerUse,
    "app.bluebubbles.sink.push | server_address | app.bluebubbles.proxy.dynamic-dns": pushPerUse,
    "app.bluebubbles.sink.push | server_address | app.bluebubbles.proxy.lan": pushPerUse,
    "app.bluebubbles.sink.push | server_address | app.bluebubbles.proxy.ngrok": pushPerUse,
    "app.bluebubbles.sink.push | server_address | app.bluebubbles.proxy.tailscale": pushPerUse,
    "app.bluebubbles.sink.push | server_address | app.bluebubbles.proxy.zrok": pushPerUse,
  ]

  private static let httpLive =
    "`HTTPService.liveKeys`: a published address changes no listener, so it does not restart"
  private static let pushPerUse =
    "read per delivery through its `serverURL` closure; `apply` restarts only for "
    + "`Settings.remoteRestartEnabled`"

  @Test("Every key one service watches and another writes is a listed decision")
  func crossServiceWatchesAreDecided() {
    var written: [String: Set<String>] = [:]
    for manifest in BuiltInManifests.all {
      for entitlement in manifest.entitlements {
        if case .writeSettings(let keys) = entitlement {
          for key in keys { written[key, default: []].insert(manifest.id.rawValue) }
        }
      }
    }
    var found: Set<String> = []
    for watcher in BuiltInManifests.all {
      for key in watcher.watchedSettingKeys {
        for writer in written[key] ?? [] where writer != watcher.id.rawValue {
          found.insert("\(watcher.id.rawValue) | \(key) | \(writer)")
        }
      }
    }
    let listed = Set(Self.crossServiceWatches.keys)
    #expect(
      found.subtracting(listed).isEmpty,
      """
      A service watches a key another service writes, and nothing says how the restart loop \
      is broken. Decide per key whether a change restarts (`HTTPService.liveKeys` is the \
      pattern), then list the triple in `crossServiceWatches` with that decision. Rule: \
      docs/agents/architecture.md, "Services and the registry".
      \(found.subtracting(listed).sorted().joined(separator: "\n"))
      """)
    #expect(
      listed.subtracting(found).isEmpty,
      "listed but no longer true; remove: \(listed.subtracting(found).sorted())")
  }

  /// Settings that legitimately need no service to react.
  ///
  /// Three kinds, and the distinction matters: values read fresh on every use (so a change
  /// applies immediately with no restart), values that only the app's own UI consumes, and
  /// bookkeeping the user never sets.
  static let readPerUseOrUIOnly: Set<String> = [
    // ntfy's OLD configuration. `NtfyDeliveryService` reads these exactly once, to adopt
    // what an existing install had, and then clears them; its live configuration is four
    // manifest fields in its own namespace, which it does watch. Nothing should react to
    // these, because after the first start of the new build nothing writes them either.
    "ntfy_topic", "ntfy_server", "ntfy_events", "ntfy_token",
    // `LicenseService`'"'"'s own bookkeeping: it writes all three, so `watchedSettingKeys`
    // subtracts them, and reacting to its own writes would restart it in a loop. The KEY is
    // watched (see `LicenseService.watchedSettings`); these are what the key produces.
    "license_token", "license_last_check", "license_disabled",
    // Read per request or per operation: a change is picked up on the next one.
    "log_level", "event_payload_codec", "auth_mode",
    "check_for_updates", "auto_install_updates", "auto_install_hour",
    "receive_beta_updates", "landing_page_path", "root_path_response",
    // Read at each cleanup sweep rather than held by a service, so a change applies to
    // the next sweep with no restart.
    "facetime_link_ttl_hours",
    // The registry's enablement pass, not a service: it is the one change that must reach a
    // service with NO instance (one that is switched off), so the registry consumes it as
    // `enablementSettings` before any watcher is consulted. `ServiceEnablementGateTests`.
    "disabled_services",
    // Read by the handler on every `POST facetime/call`, so turning it off refuses the very
    // next call. Deliberately NOT watched: nothing about the helper or its injection changes,
    // so restarting the Private API service (which terminates Messages and FaceTime) would
    // be a violent way to apply a permission check.
    "facetime_outgoing_calls",
    // Applied at launch only, and honestly so: they describe how the process itself was
    // started and cannot change without restarting it.
    "start_delay",
    "auto_start_method", "start_minimized", "hide_dock_icon", "dock_badge",
    "auto_lock_mac", "open_findmy_on_startup",
    // Bookkeeping, never user-set. `last_run_version` is the app's own note to itself.
    "last_run_version",
    "last_fcm_restart", "legacy_config_imported",
    // Migration bookkeeping. Read once BEFORE the server is composed: the whole point is
    // that they decide whether it may be composed at all, so there is no running service
    // for one of them to restart, and watching them would be watching for a change that
    // can only happen while nothing is listening. See `MigrationStateStore`.
    "migration_settings_state", "migration_push_state", "migration_certificates_state",
    "migration_plaintext_secrets_state", "migration_saved_records_state",
    // The setup walkthrough's own state. Written by the app, read by the app, and in
    // `app.db` rather than `UserDefaults` because it describes THIS SERVER — see
    // `Settings.onboardingComplete`. No service has anything to do with it.
    "onboarding_complete", "onboarding_selections",
    // How much of Home is shown. A preference about this server's page, read and written by
    // the app alone; see `Settings.homeDetail`.
    "home_detail",
    // TLS provenance. WRITTEN by the HTTP service and read back by it on the next start:
    // there is nothing for a service to react to, because the only thing that changes them
    // is a certificate being installed, which already restarts the listener.
    "tls_certificate_origin", "tls_certificate_expires_at",
  ]

  /// Keys declared before the service that will watch them exists. **Should be empty.**
  ///
  /// Deliberately NOT folded into `readPerUseOrUIOnly`, which means "legitimately needs no
  /// service to react". These do need one; it has not been written yet. Collapsing the two
  /// would turn a debt into a decision, and this repository has enough evidence about what
  /// happens to a temporary entry in a permanent list: the baseline that becomes a
  /// suppression list, the comment that outlives the code it describes.
  ///
  /// The rule for this set is that entries LEAVE it. One that has sat here across a release
  /// is a setting the user can move with nothing listening, which is the exact failure
  /// `unwatchedSettingsAreAccountedFor` exists to catch.
  static let declaredAheadOfItsService: Set<String> = []
}
