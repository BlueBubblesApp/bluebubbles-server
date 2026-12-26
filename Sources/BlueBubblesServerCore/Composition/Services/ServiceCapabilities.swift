//  ServiceCapabilities
//  The capabilities only a service composes.
//
//  `BBInterfaces/Capabilities.swift` holds the protocols the handlers, the composition root
//  and the SwiftUI app share, and `BBHandlers/HandlerCapabilities.swift` holds the ones only
//  a handler composes. These are the third case, and they are INTERNAL: unlike the handler
//  capabilities, whose composers are in another module, nothing outside this one declares or
//  satisfies these.
//
//  That is load-bearing for `RuntimePublishing`. Publishing a runtime into the container is a
//  service's privilege and nobody else's: a handler that could hand the container a Private
//  API client, or withdraw the one that is there, would be a bug that type-checks. Keeping
//  the protocol internal to this module means a handler cannot even name it.
//
//  A capability with one consumer is not here: that service's `Host` is a value naming what
//  it is built from (`ProxyServiceHost`, `MCPServiceHost` and the rest), projected from the
//  container in `registerServices`, which a test builds without a container. What is here is
//  what several services compose, or what a test drives through a narrow fake.
//
//  See `docs/agents/architecture.md`.

import BBAudit
import BBIMessage
import BBInterfaces
import BBServiceKit
import Foundation

// MARK: - Settings

/// A service's settings, narrowed to what its manifest declares.
///
/// **The only way a service reaches settings.** `SettingsProviding` hands over the store
/// itself, and a service holding the store can read and write any key whatever its manifest
/// says, so `ScopedSettings` was a convention every service had to opt into rather than a
/// check: ntfy read and wrote four core keys it never declared, straight past it. A service
/// is handed this instead, and the store is what the composition root keeps.
/// `ServiceHostPolicyTests` refuses `SettingsProviding`, `SettingsStore` and a
/// hand-built `ScopedSettings` anywhere under `Composition/Services/`, and refuses a scope
/// asked for with any manifest but the asking service's own.
///
/// The handlers keep `SettingsProviding`. A handler is the request layer, not a component
/// with a manifest and a permissions list, so there is nothing for a scope to check it
/// against; the boundary this protects is the one a third-party plugin will sit behind.
protocol ScopedSettingsProviding: Sendable {
  func scopedSettings(for manifest: ServiceManifest) -> ScopedSettings
}

// MARK: - An assistant's scheduled message

/// Whether a message an MCP assistant scheduled may still be sent, asked by the scheduler
/// when the message comes due, and the sending of it.
///
/// The answer is the MCP service's (`MCPService.scheduledSendRefusal(of:host:now:)`), from
/// its own fields and the token's row, neither of which the scheduler may read. Without the
/// question, revoking a token or switching Allow Sending off would leave everything the
/// assistant had already queued to go out.
protocol AssistantScheduleAdmitting: Sendable {
  func assistantScheduleRefusal(
    clientID: String, chatGUID: String?, at now: Date
  ) async -> AssistantScheduleRefusal?

  /// Runs `send`, which makes `request`, so that assistants listening for new messages do not
  /// take it for one. With the MCP service off nobody is listening, and `send` is only run.
  func sendForAssistant(
    _ request: MessageSender.SendTextRequest,
    _ send: @Sendable () async throws -> MessageSender.SendOutcome
  ) async throws
}

extension AssistantScheduleAdmitting {
  func assistantScheduleRefusal(
    clientID: String, at now: Date
  ) async -> AssistantScheduleRefusal? {
    await assistantScheduleRefusal(clientID: clientID, chatGUID: nil, at: now)
  }
}

// MARK: - Recording

/// The audit recorder, for a service that records what it did.
///
/// Service-only on purpose. A handler records nothing directly: the request it is handling
/// is recorded by the dispatcher, and what it changes is recorded by the interface that
/// changed it, so a handler able to write its own audit records would be a second author of
/// the same history.
protocol AuditRecorderProviding: Sendable {
  var auditLog: AuditRecorder { get }
}

// MARK: - Reporting a change in health

/// A service whose health moves while it runs (a tunnel dropping, a helper connecting)
/// tells the registry, so `healthChanges()` reflects it. Transitions the registry performs
/// itself need no report.
///
/// The service names itself (`Self.id`) so the registry re-reads that one service's `health`
/// rather than every service's: several getters do real work, and a reporter on a short
/// schedule would otherwise put all of it on that schedule.
protocol HealthChangeReporting: Sendable {
  func serviceHealthDidChange(_ id: ServiceIdentifier) async
}

/// Reading what a returning network should restart, and asking for one service to be
/// restarted.
///
/// **Two methods, not the registry**, for the reason `SettingsChangeRouting` exists one layer
/// down: a service handed a `ServiceRegistry<AppContext>` could start, stop and re-register
/// anything, which inverts the relationship — the registry owns services, not the other way
/// round — and would drag the whole application context into any test of the policy. This
/// narrows it to the two operations a recovery pass needs, and `AppContext` forwards them to
/// the registry it already holds weakly, exactly as `serviceHealthDidChange(_:)` does.
///
/// The policy is deliberately NOT here. This hands back what each service says about itself
/// (`ServiceRecovery`, never its health, which is for a person) and leaves the decision to the
/// caller, so the rule lives in the service that implements it and can be tested without a
/// registry at all.
protocol ServiceRecoveryDriving: Sendable {
  func serviceRecovery() async -> [ServiceIdentifier: ServiceRecovery]
  func restartService(_ id: ServiceIdentifier) async
}

/// Telling the registry that macOS has granted a permission.
///
/// One method rather than the registry, for the reason `ServiceRecoveryDriving` gives. Which
/// services the grant reaches is decided from their manifests, on the far side of this, so the
/// monitor that notices one needs no list of who cares.
protocol PermissionGrantRouting: Sendable {
  func permissionsGranted(_ permissions: Set<PermissionID>) async
}

/// Stopping the coordinators that poll a helper, without building one that was never used.
///
/// The FaceTime hand-off watchers and a pending app restart poll the helper; when the
/// service that owns the helper stops, they must stop with it. Asking for each coordinator
/// in order to stop it would build one on every stop of a server that never used either.
protocol HelperCoordinatorStopping: Sendable {
  func stopHelperCoordinators() async
}

// MARK: - Publishing a runtime into the container

/// Handing a runtime to the container, under its key, and taking it back.
///
/// The other direction of the capability model. A service is not only a consumer of the
/// container: five of them CONSTRUCT something while they run (the Private API client, the
/// push service, the contacts ingestor, the search index's reindex hook, the MCP endpoint) and
/// hand it over through a `PublishedSlot` so that handlers, the app and `interfaces()` can
/// reach it. What each one is, and what a write to it does, is its `RuntimeKey`;
/// `RuntimePublications` is where it lands.
///
/// One protocol for every key, and internal on purpose: a handler cannot name it, so a handler
/// able to hand the container a Private API client (or withdraw the one that is there) is not
/// a bug that can be written. A publish and its withdrawal are one protocol, never two, so a
/// service that can hand something over is the thing that takes it back.
protocol RuntimePublishing: Sendable {
  func publish<Value>(_ value: Value, at key: RuntimeKey<Value>) async
  func withdraw<Value>(_ key: RuntimeKey<Value>) async
}

/// The search index file, for the one service that fills and removes it.
///
/// Handed over rather than constructed, because the REPOSITORY holds the same instance and
/// the two have to mean the same file. A service that built its own would fill a database
/// nothing reads.
protocol SearchIndexProviding: Sendable {
  var searchIndex: SearchIndexStore { get }
}

/// Re-reading a message the index already holds, because what it says has changed.
///
/// The search index is built by walking `message.ROWID` upward, which is what makes it
/// COMPLETE: every row is seen exactly once and nothing can be suppressed out of it. The cost
/// of that shape is that it never looks back, so a message edited or unsent after it was
/// indexed keeps the words it used to have and a search finds it by a word it no longer
/// contains.
///
/// The obvious repair — query for recently edited rows — is not available: `chat.db` has no
/// index on `date_edited`, so "what changed lately" plans as `SCAN message` plus a temp
/// b-tree over four hundred thousand rows, once a minute, for the eighty-one rows that had
/// ever been edited in the database measured. The message watcher has already computed exactly
/// this, so it tells the index rather than the index asking.
protocol MessageReindexing: Sendable {
  /// Re-reads these rows and makes the index agree with them.
  ///
  /// Takes row ids rather than text so the decision about what a message SAYS stays in one
  /// place. A row that has lost its text is removed from the index; a row that never had any
  /// is a no-op.
  func reindex(rowIDs: [Int64]) async
}

/// Reading the published reindexer, for a service that notices messages changing.
///
/// `async`, because what it reads is published state on `RuntimePublications`, an actor, and
/// therefore costs a hop.
protocol MessageReindexerProviding: Sendable {
  func messageReindexer() async -> (any MessageReindexing)?
}
