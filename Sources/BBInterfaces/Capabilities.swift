//  Capabilities
//  What a consumer of the interfaces layer is allowed to reach.
//
//  Taking the whole application context (roughly forty-five properties spanning storage,
//  domain, delivery and cross-cutting concerns) in order to use two or three of them is an
//  undeclared dependency: the signature says "everything", so nothing states what the caller
//  actually needs, nothing can be constructed without constructing all of it, and the caller
//  cannot be exercised without a running server behind it.
//
//  These are the capabilities instead. Each is small and named for what it offers; a caller
//  composes the ones it uses (`some InterfaceProviding & AlertProviding`), and that
//  composition IS its dependency list. The composition root's container conforms to all of
//  them, so wiring is unchanged, but a test can stand up one struct with two members rather
//  than two databases and a service registry.
//
//  They live HERE, in the domain layer, rather than beside the HTTP controllers, because
//  three consumers compose them: the controllers, the composition root, and the SwiftUI app.
//  Only one of those is an HTTP concern, and putting the protocols in the controller module
//  made the app link the HTTP layer purely to name `PushSetupProviding`.
//
//  The converse holds too. A capability that ONLY a handler composes (access control, token
//  auth) lives in `BBHandlers/HandlerCapabilities.swift`, so this module does not import the
//  auth layer to name two protocols nothing here uses.
//
//  Isolation note: a requirement is `async` when what answers it is state that changes while
//  the server runs and lives on an actor (the published Private API client, the push service,
//  the registry), and synchronous when it is a binding to a type that does its own
//  synchronization. The split below follows that, not taste: a synchronous requirement over
//  actor state could only be answered by a stale copy.

import BBAppStore
import BBContacts
import BBCore
import BBDiagnostics
import BBEvents
import BBFaceTime
import BBHTTPClient
import BBIMessage
import BBLicenseModel
import BBMedia
import BBPersistence
import BBPrivateAPI
import BBPrivateAPIContract
import BBPushKit
import BBSerialization
import BBSettings
import BBSystem
import BBUpdates
import Foundation
import Logging

// MARK: - The interfaces layer

package protocol InterfaceProviding: Sendable {
  func interfaces() async -> ServerInterfaces?
}

extension InterfaceProviding {
  /// The interfaces, or `InterfaceError.unavailable` naming Full Disk Access.
  ///
  /// One refusal for every caller, in the layer's own vocabulary: its HTTP projection is the
  /// 503 `Server Error` a route declaring `.chatDatabase` has always answered without
  /// `chat.db`, byte for byte (`ChatDatabaseRequirementTests`). A handler does not call this;
  /// it is registered with `register(_:reading:_:)` and handed the interfaces.
  package func requireInterfaces() async throws -> ServerInterfaces {
    guard let interfaces = await interfaces() else {
      throw InterfaceError.unavailable(InterfaceError.chatDatabaseUnreadable)
    }
    return interfaces
  }
}

// MARK: - Cross-cutting

/// The whole settings store, for the handlers and the app.
///
/// **Never a service.** A service is handed its manifest's scope through
/// `ScopedSettingsProviding` (in the composition root), because a service holding the store
/// can touch any key whatever its permissions list says. `ServiceHostPolicyTests` holds
/// that.
package protocol SettingsProviding: Sendable {
  var settings: SettingsStore { get }
}

extension SettingsProviding {

  /// The one gate for a route behind a user-facing switch: `InterfaceError.serviceDisabled`
  /// unless `setting` is on.
  ///
  /// FaceTime is a capability a user turns on, exactly like the Messages Private API, so it
  /// is a toggle in Settings rather than a flag. The sentence names the setting so a client
  /// is told what to switch on rather than that a route does not exist.
  package func requireOn(_ setting: Setting<Bool>) async throws {
    guard await settings.get(setting) else {
      throw InterfaceError.serviceDisabled(
        "\(setting.presentation?.label ?? setting.key) is disabled on this server. "
          + "Enable `\(setting.key)` in the server settings to use it.",
        service: nil)
    }
  }

  /// The same gate for a feature flag, whose refusal carries the flag's own reason: the text
  /// a client shows is the text the settings screen shows.
  package func requireOn(_ flag: FeatureFlag) async throws {
    guard await settings.isEnabled(flag) else {
      throw InterfaceError.serviceDisabled(
        "\(flag.summary) is disabled on this server. \(flag.rationale) "
          + "Enable `\(flag.key)` in the server settings to use it.",
        service: nil)
    }
  }
}

package protocol AlertProviding: Sendable {
  var alerts: AlertCenter { get }
}

package protocol LoggerProviding: Sendable {
  var logger: Logger { get }
}

/// The event bus, for anything that emits events or registers a sink on it.
package protocol EventPublishing: Sendable {
  var events: EventBus { get }
}

/// The sink that fans an event out to the notification providers (ntfy today).
///
/// Separate from `EventPublishing` because registering the sink and configuring what is
/// behind it are different jobs: the bus is what every emitter touches, and this is what
/// only the service that owns notification delivery does.
package protocol NotificationSinkProviding: Sendable {
  var notifications: NotificationSink { get }
}

/// How a payload is encoded for a particular client or endpoint.
///
/// Its own capability rather than a member of `ServerStatusProviding`, which refines it: a
/// delivery service negotiates codecs and has no business reading this Mac's system
/// information, and `server/info` wants both.
package protocol CodecProviding: Sendable {
  var codecs: CodecNegotiator { get }
}

// MARK: - Data

package protocol ContactIndexProviding: Sendable {
  var contacts: ContactIndex { get }
}

/// The one contact interface: what the contact routes, the MCP tools, FindMy's names and the
/// app's Contacts page all read and write through.
///
/// Its own capability, NOT a member of `ServerInterfaces`: that bundle is nil without Full
/// Disk Access, and contacts live in `app.db` and the address book. Reached through it, a
/// contact was refused for a permission it does not need. A `let`, not a function: the one
/// instance asks for the published ingestor per call, so nothing it holds goes stale.
package protocol ContactInterfaceProviding: Sendable {
  var contactInterface: ContactInterface { get }
}

/// The server's OWN database: settings, webhooks, devices, scheduled messages.
///
/// Distinct from `MessageSourceProviding`, which is Apple's `chat.db` and is read-only.
package protocol AppDatabaseProviding: Sendable {
  var appDatabase: AppDatabase { get }
}

/// The `chat.db` read path and the serializer that projects rows from it.
///
/// Both are optional for one reason (Full Disk Access may not have been granted) so they
/// are one capability rather than two that are always absent together. A holder that has
/// `chatDatabase` has message access; there is no third state. They can arrive while the server
/// runs, when that permission does, so read them when you start rather than when you are made.
/// The registry's gate opens the path before each attempt, and a retry under the restart policy
/// reuses the instance it made first.
package protocol MessageSourceProviding: Sendable {
  var chatDatabase: ChatDatabase? { get }
  var serializer: MessageSerializer? { get }
}

/// Server administration: alerts, totals, webhooks, backups.
package protocol AdminInterfaceProviding: Sendable {
  var admin: AdminInterface { get }
}

package protocol ScheduleProviding: Sendable {
  var schedule: ScheduleInterface { get }
}

/// The Firebase credentials in the Keychain, and no other Keychain item.
///
/// There is deliberately no capability over the secret store itself. Whoever holds the store
/// can read every secret the server keeps (the server password, the token-signing key, the
/// webhook signing secrets, the TLS private key, every service's credential), and a secret is
/// never declarable, so nothing could say which of them a holder may read. This is the two
/// Firebase documents and the operations `PushCredentialStore` defines over them, which is
/// all the push service and the push routes need.
///
/// It must answer from the SHARED Keychain store the rest of the server writes through. A
/// store of its own would find no credentials: push would decline to run and the client
/// configuration route would answer 404 on a server where Firebase is set up.
package protocol PushCredentialProviding: Sendable {
  var pushCredentials: PushCredentialStore { get }
}

/// Registered push devices: a client registering its token, the tokens the delivery path
/// reads, and pruning the ones Firebase has rejected.
///
/// Separate from `PushCredentialProviding`, which the registration routes also compose, so
/// that the push service can hold the credentials without the devices and the reverse.
package protocol DeviceDirectoryProviding: Sendable {
  var deviceDirectory: DeviceDirectory { get }
}

// MARK: - The helper

/// The Private API, resolved per call.
///
/// A function rather than a property, because the helper connects, drops and reconnects
/// while the server runs: a reference captured once would be stale within minutes of a
/// helper restart, and every Private API route would report it as unavailable.
package protocol PrivateAPIProviding: Sendable {
  func privateAPIClient() async -> (any PrivateAPI)?
}

/// The injection runtime, when the server manages it. Distinct from `PrivateAPIProviding`:
/// that is the connection, this is the process control that can relaunch an app WITH its
/// helper inserted.
package protocol PrivateAPIRuntimeProviding: Sendable {
  var privateAPIRuntime: PrivateAPIRuntime? { get async }

  /// Every runtime the container holds from now on: a new one when the Private API service
  /// publishes one, nil when it withdraws it. Only a change of RUNTIME is sent; republishing
  /// the same one (a helper switch moving while the service runs) is not.
  ///
  /// For a follower that has to re-point at the runtime that replaced the one it followed,
  /// which otherwise has nothing to hear: the publication is a write to the container, not a
  /// transition the registry performs. A follower reads `privateAPIRuntime` for the state
  /// before the first change.
  func privateAPIRuntimeChanges() -> AsyncStream<PrivateAPIRuntime?>
}

// MARK: - Subsystems

/// This server's subscription entitlement, read-only.
///
/// Read-only ON PURPOSE. The discovery endpoint and the app's license page both need to KNOW
/// the status; neither has any business refreshing it, which is `LicenseService`'s schedule to
/// own. And nothing here can reach the license key: the runtime behind this has no method that
/// returns one.
package protocol LicenseStatusProviding: Sendable {
  func licenseStatus() async -> LicenseStatus
}

package protocol FaceTimeProviding: Sendable {
  /// The FaceTime operations, over whichever helper is connected right now. Built per call
  /// for the reason `PrivateAPIProviding` is a function: the helper comes and goes.
  func faceTimeInterface() async -> FaceTimeInterface
  /// The coordinator itself: the app's maintenance page and the Private API service reach
  /// it directly to stop watchers and run the periodic cleanup. A handler does not.
  func faceTime() async -> FaceTimeCoordinator
}

/// This Mac's sticker library: reading it, and the writes over whichever helper is connected
/// right now.
///
/// The store itself is not vended. It may be absent for two reasons a client sees the same
/// way (a Mac that has never had a sticker has no `stickers.stickerdb`, and one without Full
/// Disk Access cannot read the group container it lives in), and `StickerInterface` is what
/// turns that into an empty list with a reason rather than an error.
package protocol StickerLibraryProviding: Sendable {
  func stickerInterface() async -> StickerInterface
}

/// Genmoji generation through Image Playground, in this process.
///
/// Not part of `ServerInterfaces`: it never reads chat.db, so it must not be gated on Full
/// Disk Access, and it needs no helper, so it is not withdrawn when the Private API is.
package protocol GenmojiProviding: Sendable {
  var genmoji: GenmojiInterface { get }
}

/// The Genmoji in this Mac's sticker store, which is Apple's library rather than one this
/// server keeps.
///
/// Always vended, never nil: a store that cannot be opened is an empty library with a reason,
/// which `GenmojiLibraryInterface.library()` reports, rather than a missing capability.
package protocol GenmojiLibraryProviding: Sendable {
  func genmojiLibrary() async -> GenmojiLibraryInterface
}

/// The signed-in account, over whichever helper is connected right now. Built per call for
/// the reason `PrivateAPIProviding` is a function: the helper comes and goes.
package protocol AccountProviding: Sendable {
  func accountInterface() async -> AccountInterface
}

package protocol FindMyProviding: Sendable {
  /// The FindMy operations, over whichever helper is connected right now, and over the one
  /// shared runtime: the gates on reaching Apple are global on purpose.
  func findMyInterface() async -> FindMyInterface
}

/// macOS permission state.
package protocol PermissionsProviding: Sendable {
  var permissions: PermissionsService { get }
}

/// Push setup, resolved per call.
///
/// A function rather than a property for the reason `PrivateAPIProviding` is: guided
/// provisioning replaces what is behind it, and a reference captured once would be stale for
/// the rest of the run.
package protocol PushSetupProviding: Sendable {
  func pushInterface() async -> PushInterface
}

/// Where uploaded bytes land before they are sent.
package protocol UploadStoring: Sendable {
  var uploads: UploadStore { get }
}

extension UploadStoring {
  /// Chunked transfers over this store: storing a slice, and sending what the last one
  /// completes. A value over the store, so it needs no conformance of its own.
  package var chunkedUploads: ChunkedAttachmentUpload { ChunkedAttachmentUpload(uploads: uploads) }
}

// MARK: - Server control and status

/// Restarting. Both are hard to reverse, which is why they are their own capability rather
/// than something every caller that happens to hold a context can reach.
package protocol ServerControlling: Sendable {
  /// Replaces the process with `execv`, so the supervisor keeps watching the same PID.
  func requestFullRestart() async
  /// Starts a restart after `delay` on a task the server owns, and returns at once.
  ///
  /// For a caller that has to answer before the restart begins: a restart tears down the
  /// listener that owes an HTTP response, so a route that awaited one would reply on a socket
  /// that no longer exists. The task belongs to the lifecycle rather than to the caller, so a
  /// second request while one is pending joins it rather than racing it; a `.process` request
  /// joining a pending `.services` restart is still performed, because the caller has already
  /// been told it will be.
  func scheduleRestart(_ kind: ServerRestart, after delay: Duration) async
}

/// Which restart `ServerControlling.scheduleRestart` performs.
package enum ServerRestart: Sendable {
  /// Every service stopped and started again, in dependency order.
  case services
  /// The process replaced; see `requestFullRestart`.
  case process
}

/// Restarting the applications this server injects into, with the helper preserved.
///
/// A function rather than a property because the coordinator is built on first use (most
/// servers never restart Messages) and it is isolated to the container.
package protocol ApplicationRestarting: Sendable {
  func applicationRestart() async -> ApplicationRestartCoordinator
}

/// What `server/info` reports about this machine and this build.
package protocol ServerStatusProviding: CodecProviding {
  var systemInfo: SystemInfoProvider { get }
  /// Whether an injected helper is connected RIGHT NOW, as distinct from whether the user
  /// asked for the Private API.
  var isHelperConnected: Bool { get async }
  func connectionMethodName() async -> String
}

/// How the hosting application performs an update.
///
/// Implemented by the SwiftUI app, which owns Sparkle, and consumed by
/// `POST /server/update/install`. The seam exists so the endpoint is written once against
/// a capability rather than against a specific host: the headless CLI has nothing to
/// relaunch and never supplies one, and the endpoint says so.
package protocol UpdateInstalling: Sendable {
  func beginUpdate(to item: AppcastItem) async
  /// What is happening to an update already found, or nil when nothing is pending.
  var installState: UpdateInstallState? { get async }

  /// Waits for the download `beginUpdate` started, for callers that asked to be told.
  ///
  /// `POST /server/update/install?wait=true` is the only caller. The reference answers once
  /// the download has finished. Accepting the flag and answering at once would tell a client
  /// that asked to wait nothing it could use: it could not tell "downloaded" from "started".
  ///
  /// Bounded rather than open-ended, because the caller is an HTTP request: a download that
  /// stalls must not hold a connection until the route's own timeout kills it with no
  /// answer at all. The outcome says which happened, so the handler can report it rather
  /// than claim success.
  func awaitDownload(timeout: Duration) async -> UpdateDownloadOutcome
}

/// How waiting for an update download ended.
package enum UpdateDownloadOutcome: Sendable, Equatable {
  /// Sparkle has the update on disk and will install it.
  case downloaded
  case failed(String)
  /// Still going when the wait ran out. Not an error: the download continues, and the
  /// client is told that rather than told it finished.
  case timedOut
  /// Nothing was downloading by the time the wait began, which is what an updater that
  /// showed its own window to the person at the Mac reports.
  case notDownloading
}

package protocol UpdateInstallerProviding: Sendable {
  var updateInstaller: (any UpdateInstalling)? { get async }
}

/// The once-per-version `server-update` announcer, for every path that checks the feed:
/// the API, the app's fallback check and Sparkle's own find. One object so the three cannot
/// each tell the clients about the same release.
package protocol UpdateAnnouncing: Sendable {
  var updateAnnouncer: UpdateAnnouncer { get }
}

/// The one outbound HTTP transport, which the composition root builds and every client that
/// leaves this machine (Google, the update feed, webhooks, the license issuer, the tool
/// downloader) is handed. Nothing below the root constructs one, so a test that composes a
/// server decides what the network answers.
package protocol HTTPTransportProviding: Sendable {
  var http: any HTTPTransport { get }
}
