//  InterfaceFactory
//  Building the interfaces layer from the collaborators the container holds.
//
//  A value over the composition's four groups and the read path, built from the groups
//  themselves rather than from a parameter each: the container is assembled from the same
//  groups, so a collaborator added to one reaches both without a second list to extend.
//  Whatever changes while the server runs (the Private API client, the push service, the
//  contacts ingestor) is a PARAMETER: `RuntimePublications` holds it and hands it in, as a
//  value the bundle it caches is built from or, for the contacts ingestor, as a closure the
//  one `ContactInterface` asks per call. So a builder here cannot read something stale,
//  because it holds nothing that can go stale, and each one can be called from a test with
//  the arguments it is about.
//
//  An interface that holds no state and reads nothing late is built ONCE, as a `let`. One
//  that reads the read path, which arrives with Full Disk Access, or that is handed a
//  published runtime, is built per call, and its comment says why.
//
//  It is also where two decisions are taken that a container must not take: whether the
//  Contacts integration is on (`contactsEnabled`, asked per call), and what the push
//  interface's "reload" is (handed in, and `ServiceControl.restartPush` in the server).
//
//  See `docs/agents/architecture.md`.

import BBAppStore
import BBAppleScript
import BBAudit
import BBBuiltIns
import BBContacts
import BBCore
import BBDiagnostics
import BBEvents
import BBFaceTime
import BBGenmoji
import BBHTTPClient
import BBIMessage
import BBInterfaces
import BBMedia
import BBPersistence
import BBPrivateAPIContract
import BBPushKit
import BBServiceKit
import BBSettings
import BBShortcuts
import BBSystem
import BBTooling
import Logging

struct InterfaceFactory: Sendable {

  let storage: ServerComposition.Storage
  let readPath: LateReadPath
  let shared: ServerComposition.SharedServices
  let transport: ServerComposition.Transport

  // What the interfaces are built over that no group holds. Built here; where the server
  // uses one itself, the container holds this same instance rather than building its own.

  /// FindMy's in-memory state and its gates on reaching Apple.
  let findMy = FindMyRuntime()
  /// Where uploaded bytes land before a send.
  let uploads = UploadStore()
  /// The one converter, so the download converts into the cache the server's stop sweeps.
  /// See `AttachmentInterface.download(guid:options:)`.
  let attachmentConversion = AttachmentConversion()
  /// What each webhook's last delivery did, kept across a restart of the sink.
  let webhookDeliveries = WebhookDeliveryTracker()

  // Built once: none holds state of its own or reads anything that arrives later.

  /// Scheduled messages. Out of the bundle for the reason `admin` is: scheduling touches
  /// only the app database.
  let schedule: ScheduleInterface
  /// The audit log's table. Nothing writes it but the recorder.
  let auditEvents: AuditRepository
  /// Registered push targets. Storage lives in `DeviceRepository`.
  let devices: DeviceRepository
  /// The registered push targets, with the delivery path's failure policy.
  let deviceDirectory: DeviceDirectory
  /// The registered webhooks: their targets, the test button, and the delivery history.
  let webhooks: WebhookDirectory
  /// Genmoji generation through Image Playground, staged into the upload store. Outside
  /// `ServerInterfaces` for the reason `admin` is: generating an image has nothing to do
  /// with the message database.
  let genmoji: GenmojiInterface
  /// A Tailscale somebody else runs on this Mac, asked on demand.
  let tailscaleOnThisMac: TailscaleOnThisMacLookup

  init(
    storage: ServerComposition.Storage,
    readPath: LateReadPath,
    shared: ServerComposition.SharedServices,
    transport: ServerComposition.Transport,
    tools: ToolManager
  ) {
    self.storage = storage
    self.readPath = readPath
    self.shared = shared
    self.transport = transport
    let database = storage.appDatabase
    self.schedule = ScheduleInterface(
      database: database, audit: shared.auditLog, events: transport.events)
    self.auditEvents = AuditRepository(database: database)
    let devices = DeviceRepository(database: database)
    self.devices = devices
    self.deviceDirectory = DeviceDirectory(repository: devices, logger: storage.logger)
    self.webhooks = WebhookDirectory(
      repository: WebhookRepository(database: database, keyring: storage.webhookSigningKeys),
      codecs: transport.codecs, deliveries: webhookDeliveries,
      transport: shared.http, logger: storage.logger)
    self.genmoji = GenmojiInterface(
      subscription: shared.license.gate(), generator: ImagePlaygroundGenmojiGenerator(),
      uploads: uploads)
    self.tailscaleOnThisMac = TailscaleOnThisMacLookup(tools: tools)
  }

  private var logger: Logger { storage.logger }

  /// Whether the Contacts integration is switched on, asked per call: an interface holding
  /// it is cached across a change to the setting, so a value read once would answer with
  /// whatever the setting said at that moment for the rest of the server's life.
  var contactsEnabled: @Sendable () async -> Bool {
    { [settings = storage.settings] in
      await ServiceEnablement.isEnabled(BuiltInManifests.ID.contacts, settings: settings)
    }
  }

  // MARK: - Over chat.db

  /// The interfaces, or nil when chat.db is not readable.
  ///
  /// Nil rather than a half-built set: every interface here reads the message database,
  /// and handing back one that cannot would move the failure from a clear "no access" to a
  /// confusing empty result on every route.
  ///
  /// - Parameter privateAPI: the Messages helper's client, when its switch is on.
  func interfaces(privateAPI: (any PrivateAPI)?) -> ServerInterfaces? {
    guard let chatDatabase = readPath.chatDatabase, let serializer = readPath.serializer else {
      return nil
    }
    // One message family for the bundle, its reader handed to the chat interface too, so
    // every message and chat route reads through one attachment-metadata cache.
    let message = MessageInterfaces(
      subscription: shared.license.gate(), chatDatabase: chatDatabase, serializer: serializer,
      privateAPI: privateAPI,
      staging: .messages, appleScript: shared.scriptSender, events: transport.events
    )
    return ServerInterfaces(
      message: message,
      chat: ChatInterface(
        subscription: shared.license.gate(), chatDatabase: chatDatabase, serializer: serializer,
        messages: message.reader,
        privateAPI: privateAPI, staging: .messages, appleScript: shared.scriptSender,
        shortcuts: shared.groupChatShortcuts, events: transport.events
      ),
      handle: HandleInterface(chatDatabase: chatDatabase, privateAPI: privateAPI),
      attachment: AttachmentInterface(
        chatDatabase: chatDatabase, privateAPI: privateAPI, conversion: attachmentConversion,
        metadataReader: message.reader.attachmentMetadata)
    )
  }

  // MARK: - Over the contact index, with no chat.db

  /// The server's one contact interface, built once by the container: the routes, the MCP
  /// tools, FindMy and the app all hold it.
  ///
  /// Outside `interfaces(privateAPI:)`, which is nil without Full Disk Access: contacts live
  /// in `app.db` and the address book, and a contact reached through that bundle was refused
  /// for a permission it does not need.
  ///
  /// - Parameter ingestor: the address-book reader as published now, asked per call, because
  ///   `ContactsService` publishes it after this is built.
  func contacts(
    ingestor: @escaping @Sendable () async -> ContactsIngestor?
  ) -> ContactInterface {
    ContactInterface(
      index: shared.contacts,
      currentIngestor: ingestor,
      isEnabled: contactsEnabled,
      askForAccess: { [permissions = shared.permissions] in
        await permissions.requestIfNeverAsked(.contacts)
      }
    )
  }

  // MARK: - Over the helper, with no chat.db

  /// - Parameter callHistory: the call log, asked for only when `recents` reads it.
  func faceTime(
    coordinator: FaceTimeCoordinator, helper: (any PrivateAPI)?,
    callHistory: @escaping @Sendable () async -> CallHistoryRepository?
  ) -> FaceTimeInterface {
    FaceTimeInterface(
      subscription: shared.license.gate(), coordinator: coordinator, privateAPI: helper,
      callHistory: callHistory, logger: logger)
  }

  /// - Parameter contacts: the server's one contact interface, so a friend is named by the
  ///   index, switch and rule a chat participant is.
  func findMy(helper: (any PrivateAPI)?, contacts: ContactInterface) -> FindMyInterface {
    FindMyInterface(runtime: findMy, privateAPI: helper, contacts: contacts, logger: logger)
  }

  func account(helper: (any PrivateAPI)?) -> AccountInterface {
    AccountInterface(privateAPI: helper, logger: logger)
  }

  func stickers(helper: (any PrivateAPI)?, repository: StickerRepository?) -> StickerInterface {
    StickerInterface(
      subscription: shared.license.gate(), staging: .messages, privateAPI: helper,
      repository: repository, logger: logger)
  }

  func genmojiLibrary(
    repository: StickerRepository?, stickers: StickerInterface
  ) -> GenmojiLibraryInterface {
    GenmojiLibraryInterface(
      subscription: shared.license.gate(), repository: repository, stickers: stickers)
  }

  // MARK: - Over app.db

  /// Server administration: alerts, totals, webhooks and backups.
  ///
  /// NOT part of `ServerInterfaces`. That bundle is nil whenever chat.db is unreadable, so
  /// every screen and route reached through it was gated on Full Disk Access: including the
  /// webhooks page, which has nothing to do with the message database. `countReads` is
  /// optional here and the counts are the only thing that needs it.
  ///
  /// Built per access, deliberately: the counts come from the read path, which opens when
  /// Full Disk Access arrives, and one built before then would answer without them for the
  /// life of the process.
  var admin: AdminInterface {
    AdminInterface(
      database: storage.appDatabase, alerts: shared.alerts,
      countReads: readPath.chatDatabase?.countReads,
      audit: shared.auditLog, webhookSigningKeys: storage.webhookSigningKeys
    )
  }

  /// What `server/info` reports as `proxy_service`.
  ///
  /// The wire value stays the SHORT name (`cloudflare`, `ngrok`) even though the setting
  /// holds a service identifier. Clients have branched on those strings for years, so the
  /// internal model changing must not change what goes out.
  func connectionMethodName() async -> String {
    ServiceIdentifier(await storage.settings.get(Settings.connectionMethod)).shortName
  }

  // MARK: - Over the Keychain

  /// The Firebase credentials, over the SHARED secret store.
  ///
  /// The secret store itself is never vended: whoever holds it can read every secret the
  /// server keeps. A consumer is handed the store that owns the items it needs, and this and
  /// `certificates` are those stores.
  ///
  /// Built per access, deliberately, like `certificates`: each is an actor over the Keychain
  /// that holds nothing of its own, and one shared instance would queue every caller's
  /// Keychain call behind the last, so a read the Keychain is slow to answer would stall the
  /// others with it.
  var pushCredentials: PushCredentialStore { PushCredentialStore(secrets: storage.secrets) }

  /// The TLS certificate and its private key, over the same store.
  var certificates: CertificateKeychainStore {
    CertificateKeychainStore(secrets: storage.secrets)
  }

  /// Which keychain the shared store keeps secrets in; `KeychainSecretStore.location()`.
  ///
  /// `@concurrent` because the first ask is a synchronous Keychain round trip, and the app
  /// asks from the main actor: run there, a slow Keychain would freeze the window.
  @concurrent
  func secretStorageLocation() async throws -> SecretStorageLocation {
    try storage.secrets.location()
  }

  /// Firebase setup.
  ///
  /// NOT part of `ServerInterfaces`: push setup is one of the few things a user can usefully
  /// do on a server that has not been granted Full Disk Access yet.
  ///
  /// - Parameters:
  ///   - service: the push service as published NOW. Built per call by the caller, never
  ///     cached: a server that started without credentials has none, and an instance built
  ///     then would report "push is not running" for the life of the process.
  ///   - reloadPush: what "apply the new credentials" does; `ServiceControl.restartPush`.
  func push(
    service: PushService?, reloadPush: @escaping @Sendable () async -> Void
  ) -> PushInterface {
    let directory = deviceDirectory
    return PushInterface(
      credentials: pushCredentials,
      settings: storage.settings,
      service: service,
      deviceTokens: { await directory.tokens() },
      reloadPush: reloadPush,
      clearDevices: { await directory.removeAll() },
      http: shared.http,
      logger: logger
    )
  }
}
