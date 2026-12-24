//  RouteTable
//  The complete /api/v1 surface, declared once.
//
//  This is a transcription of the reference's route table, and it is deliberately one: the
//  parity harness diffs this table against the Node server's registered routes, so a route
//  that is "obviously redundant" here is a route a client is calling.
//
//  Three things about it are load-bearing and look like mistakes if you don't know:
//
//    1. ORDER MATTERS. Routes register in declaration order and the first match wins, so a
//       `:guid` catch-all placed before a literal sibling swallows it. `PUT /contact/:id`
//       must precede `GET /contact/external/:externalId`, and every group's `:guid` routes
//       come last. Reordering this file for tidiness breaks routing.
//
//    2. DUPLICATE HANDLERS ARE INTENTIONAL. `POST :guid/participant` and
//       `POST :guid/participant/add` both add a participant; `PUT /contact` and
//       `PUT /contact/:id` are both update. Different client versions call different ones.
//
//    3. PER-ROUTE TIMEOUTS DIFFER BY ORDERS OF MAGNITUDE. Attachment download gets 30
//       minutes, force-download 60, update install 30, and the macOS group 30 seconds.
//       The routes that take a file in their body are declared `body: .file`, which reads
//       the file to disk as it arrives and gives it `uploadRequestTimeout` to do so.
//       Applying one default would break large transfers on slow tunnels.
//
//  The types a route is declared with are in `RouteModel.swift`. Everything the reference
//  does not have is `AdditiveRoutes`, one file per family (`AdditiveRoutes+<Family>.swift`),
//  so this file stays the transcription and nothing else.
//
//  See `docs/agents/api.md`.

import BBAuth
import BBLicenseModel
import BBRouteContract
import Foundation

// MARK: - The table

package enum RouteTable {

  /// Where new, non-Node surface mounts. See `RouteGroup.apiVersion`.
  package static let latestVersion = 2

  /// How long a request's BODY may take to arrive. It bounds the read, not the handler.
  package static let defaultRequestTimeout = Duration.seconds(60)
  /// The body read for a route that takes a file. A large video over a slow tunnel or a
  /// phone's uplink does not arrive in a minute, and a body that misses the deadline is a
  /// 504 after the client has already spent the upload, so every route declared
  /// `body: .file` gets this rather than the default. `RouteTimeoutTests` holds the list.
  package static let uploadRequestTimeout = Duration.seconds(300)
  package static let defaultResponseTimeout = Duration.seconds(300)

  /// The `/api/v1` surface, and ONLY that.
  ///
  /// This array is what the parity fixture is diffed against, in both directions, so
  /// nothing may be added to it that the reference's versioned API does not have. Anything
  /// else belongs in `AdditiveRoutes` or in `alwaysMounted` below.
  package static let groups: [RouteGroup] = [
    general, macOS, iCloud, server, fcm, attachment, chat, message,
    handle, faceTime, contact, backup, webhook,
  ]

  /// What every server mounts, whatever its settings.
  ///
  /// `groups` plus the landing page. The two are separate because they answer different
  /// questions: `groups` is "what does the versioned API expose", which the parity harness
  /// owns, and this is "what does the router mount", which is what the server actually
  /// serves. The reference draws the same line: it serves `/` outside its versioned API.
  package static let alwaysMounted: [RouteGroup] = groups + [landing]

  /// Every v1 route, resolved against its group, in registration order.
  ///
  /// Its path is `/api/v1` + group prefix + route path, with empty components dropped, which
  /// is how `GET /api/v1/contact` (empty route path) and `GET /api/v1/ping` (empty group
  /// prefix) both come out right.
  package static func mountedRoutes() -> [ResolvedRoute] { resolve(groups) }

  /// Every route this server can serve, v1, the landing page and every additive group,
  /// whether or not this build or these settings mount it.
  ///
  /// For what is read off a route rather than mounted from it (its rule set, its success
  /// message): those have to be found for a route however the server is configured.
  package static var everyRoute: [RouteDefinition] {
    (alwaysMounted + AdditiveRoutes.all.map(\.group)).flatMap(\.routes)
  }

  /// Every route that acts on the Mac or the server process, as `"POST /api/v1/mac/lock"`:
  /// each one declared `disruptsHost` anywhere this server can mount it, v1 or additive.
  ///
  /// The form a recorded fixture's route takes, so a harness can refuse a request without
  /// knowing the table. Derived, never listed: a second list is the one a new route is
  /// left off.
  package static var hostDisruptingRoutes: Set<String> {
    Set(
      resolve(alwaysMounted + AdditiveRoutes.all.map(\.group))
        .filter(\.route.disruptsHost)
        .map { "\($0.method.rawValue) \($0.path)" })
  }

  /// Where a route mounts. The one derivation, so the router and the parity tests cannot
  /// disagree about it.
  package static func path(of route: RouteDefinition, in group: RouteGroup) -> String {
    let versionComponents = group.mountsAtRoot ? [] : ["api", "v\(group.apiVersion)"]
    let components = (versionComponents + [group.prefix, route.path])
      .filter { !$0.isEmpty }
    // A root-mounted group with an empty prefix and an empty path is `/` itself, which
    // joins to the empty string; hence the explicit floor rather than "/" + "".
    return components.isEmpty ? "/" : "/" + components.joined(separator: "/")
  }

  /// `GET /`: the landing page.
  ///
  /// NOT in `groups`, and that is deliberate on both counts. It is not additive surface
  /// either: the reference serves it too, mounted at the root rather than in its
  /// versioned API table.
  /// `Tools/route-table/extract.py` scans only the `api` definition, so this route is outside
  /// the parity set by construction: putting it in `groups` would fail the "adds nothing to
  /// the Node route set" test for a route the Node server does in fact serve.
  ///
  /// Unauthenticated, matching Node's `unprotected` middleware, and so the route an
  /// internet-wide scanner reaches. By default it answers the router's own 404, the same
  /// response as a path this server does not have, so it reveals nothing about what is
  /// listening; an operator may choose a 403 or an HTML page of their own instead
  /// (`Settings.rootPathResponse`, `LandingHandlers`). No BlueBubbles client reads it.
  package static let landing = RouteGroup(
    "Index", mountsAtRoot: true,
    routes: [
      .init(.get, "", .uiIndex, requires: .unauthenticated, response: .uiIndex)
    ]
  )

  // MARK: General

  static let general = RouteGroup(
    "General",
    routes: [
      .init(.get, "ping", .generalPing, message: "Ping received!")
    ])

  // MARK: macOS

  static let macOS = RouteGroup(
    "macOS", prefix: "mac", responseTimeout: .seconds(30),
    routes: [
      // Locks the screen; nothing recovers from it without the operator's password.
      .init(
        .post, "lock", .macLock, scope: .serverAdmin, disruptsHost: true,
        input: MacLockInput.input,
        message: "Successfully executed lock command!"),
      // Quits and relaunches Messages.app, dropping whatever the operator was doing in it.
      .init(
        .post, "imessage/restart", .macRestartMessages, scope: .serverAdmin, disruptsHost: true,
        input: MacRestartMessagesInput.input,
        message: "Successfully restart the Messages App!"),
    ])

  // MARK: iCloud
  //
  // FindMy lives under this prefix rather than its own. `findmy/devices` works without the
  // helper (it reads a cache file); `findmy/friends` does not.

  static let iCloud = RouteGroup(
    "iCloud", prefix: "icloud",
    routes: [
      .init(
        .get, "account", .icloudAccountInfo, requires: .privateAPI,
        message: "Successfully fetched account info!"),
      .init(
        .post, "account/alias", .icloudChangeAlias, scope: .serverAdmin, requires: .privateAPI,
        input: IcloudChangeAliasInput.input,
        message: "Successfully changed iMessage Alias!"),
      .init(
        .get, "contact", .icloudContactCard, requires: .privateAPI,
        input: IcloudContactCardInput.input,
        message: "Successfully fetched contact card!"),
      .init(
        .get, "findmy/devices", .findmyDevices,
        message: "Successfully fetched Find My device locations!"),
      .init(
        .post, "findmy/devices/refresh", .findmyRefreshDevices,
        input: FindmyRefreshDevicesInput.input,
        message: "Successfully refreshed Find My device locations!"),
      .init(
        .get, "findmy/friends", .findmyFriends, requires: .privateAPI,
        message: "Successfully fetched Find My friends locations!"),
      .init(
        .post, "findmy/friends/refresh", .findmyRefreshFriends, requires: .privateAPI,
        input: FindmyRefreshFriendsInput.input,
        message: "Successfully refreshed Find My friends locations!"),
    ])

  // MARK: Server

  static let server = RouteGroup(
    "Server", prefix: "server",
    routes: [
      .init(.get, "info", .serverInfo),
      .init(.get, "logs", .serverLogs, scope: .serverAdmin, input: ServerLogsInput.input),

      // Both restarts are GET. Non-idempotent verbs behind GET is not what we would
      // choose, but clients issue them as GET. Each tears down every service, or the whole
      // process, under whatever is driving it.
      .init(
        .get, "restart/soft", .serverRestartServices, scope: .serverAdmin, disruptsHost: true,
        message: "Successfully kicked off services restart!"),
      .init(
        .get, "restart/hard", .serverRestartAll, scope: .serverAdmin, disruptsHost: true,
        message: "Successfully kicked off re-launch process!"),

      .init(.get, "update/check", .serverCheckUpdate, scope: .serverAdmin),
      // Downloads and installs a new build of the server.
      .init(
        .post, "update/install", .serverInstallUpdate,
        scope: .serverAdmin, disruptsHost: true, responseTimeout: .seconds(1800),
        input: ServerInstallUpdateInput.input),

      .init(.get, "alert", .serverAlerts, input: ServerAlertsInput.input),
      .init(.post, "alert/read", .serverMarkAlertRead, input: ServerMarkAlertReadInput.input),

      // A brute-force target: unauthenticated guessing is cheap here because it is a plain
      // GET with a small response. Failure-only rate limiting covers it.
      .init(.get, "statistics/totals", .serverStatTotals, input: ServerStatTotalsInput.input),
      .init(
        .get, "statistics/media", .serverStatMedia, requires: .chatDatabase,
        input: ServerStatMediaInput.input),
      .init(
        .get, "statistics/media/chat", .serverStatMediaByChat, requires: .chatDatabase,
        input: ServerStatMediaByChatInput.input),
    ])

  // MARK: FCM

  static let fcm = RouteGroup(
    "FCM", prefix: "fcm",
    routes: [
      .init(
        .post, "device", .fcmRegisterDevice, scope: .serverAdmin,
        input: FcmRegisterDeviceInput.input,
        message: "Successfully added device!"),
      // Synthesizes `oauth_client[]` when Google omits it. Clients break without that key.
      .init(.get, "client", .fcmClientConfig, scope: .serverAdmin),
    ])

  // MARK: Attachment

  static let attachment = RouteGroup(
    "Attachment", prefix: "attachment",
    routes: [
      .init(.get, "count", .attachmentCount, requires: .chatDatabase),
      .init(
        .post, "upload", .attachmentUpload, scope: .messagesWrite, requires: .privateAPI,
        body: .file, input: AttachmentUploadInput.input),

      .init(
        .get, ":guid/download", .attachmentDownload,
        scope: .attachmentsRead, requires: .chatDatabase, responseTimeout: .seconds(1800),
        input: AttachmentDownloadInput.input, response: .attachmentDownload),
      .init(
        .get, ":guid/download/force", .attachmentForceDownload,
        scope: .attachmentsRead, requires: [.privateAPI, .chatDatabase],
        responseTimeout: .seconds(3600), input: AttachmentForceDownloadInput.input,
        response: .attachmentForceDownload),
      .init(
        .get, ":guid/blurhash", .attachmentBlurhash, scope: .attachmentsRead,
        requires: .chatDatabase, input: AttachmentBlurhashInput.input, response: .attachmentBlurhash
      ),
      .init(
        .get, ":guid/live", .attachmentDownloadLive,
        scope: .attachmentsRead, requires: .chatDatabase, responseTimeout: .seconds(1800),
        response: .attachmentDownloadLive),
      .init(
        .get, ":guid", .attachmentFind, scope: .attachmentsRead, requires: .chatDatabase,
        input: AttachmentFindInput.input),
    ])

  // MARK: Chat

  static let chat = RouteGroup(
    "Chat", prefix: "chat", requires: .chatDatabase,
    routes: [
      // Creating a chat works without the helper, but only PARTLY, which is why this is
      // not gated on `.privateAPI`.
      //
      // One-to-one: AppleScript, by sending to the participant. Group: the user-installed
      // Shortcut, because AppleScript has had no group path since Big Sur. A group request
      // on a server with neither refuses with an explanation naming the setting that fixes
      // it; see `ChatInterface.create`. Gating the whole route would take away the
      // one-to-one case that has always worked here.
      .init(
        .post, "new", .chatCreate, scope: .chatsWrite, input: ChatCreateInput.input,
        message: "Successfully created chat!"),
      .init(.get, "count", .chatCount, input: ChatCountInput.input),
      .init(.post, "query", .chatQuery, input: ChatQueryInput.input),

      .init(.get, ":guid/message", .chatMessages, input: ChatMessagesInput.input),
      .init(
        .get, ":guid/share/contact/status", .chatShouldShareContact, requires: .privateAPI,
        message: "Successfully got contact sharing status!"),
      .init(
        .post, ":guid/share/contact", .chatShareContact,
        scope: .chatsWrite, requires: .privateAPI, input: ChatShareContactInput.input,
        message: "Successfully shared contact info!"),
      .init(
        .post, ":guid/read", .chatMarkRead, scope: .chatsWrite, requires: .privateAPI,
        input: ChatMarkReadInput.input,
        message: "Successfully marked chat as read!"),
      .init(
        .post, ":guid/unread", .chatMarkUnread, scope: .chatsWrite, requires: .privateAPI,
        input: ChatMarkUnreadInput.input,
        message: "Successfully marked chat as unread!"),
      .init(
        .post, ":guid/leave", .chatLeave, scope: .chatsWrite, requires: .privateAPI,
        input: ChatLeaveInput.input,
        message: "Successfully left chat!"),

      // Four routes, two handlers. POST/DELETE :guid/participant is the older form and
      // POST :guid/participant/{add,remove} the newer; both ship.
      .init(
        .post, ":guid/participant", .chatAddParticipant,
        scope: .chatsWrite, requires: .privateAPI, input: ChatAddParticipantInput.input),
      .init(
        .delete, ":guid/participant", .chatRemoveParticipant,
        scope: .chatsWrite, requires: .privateAPI, input: ChatRemoveParticipantInput.input),
      .init(
        .post, ":guid/participant/add", .chatAddParticipant,
        scope: .chatsWrite, requires: .privateAPI, input: ChatAddParticipantInput.input),
      .init(
        .post, ":guid/participant/remove", .chatRemoveParticipant,
        scope: .chatsWrite, requires: .privateAPI, input: ChatRemoveParticipantInput.input),

      .init(
        .post, ":guid/typing", .chatStartTyping, scope: .chatsWrite, requires: .privateAPI,
        input: ChatStartTypingInput.input,
        message: "Successfully started typing!"),
      .init(
        .delete, ":guid/typing", .chatStopTyping, scope: .chatsWrite, requires: .privateAPI,
        input: ChatStopTypingInput.input,
        message: "Successfully stopped typing!"),

      .init(
        .post, ":guid/icon", .chatSetGroupIcon, scope: .chatsWrite, requires: .privateAPI,
        body: .file, input: ChatSetGroupIconInput.input,
        message: "Successfully set group chat icon!"),
      .init(
        .delete, ":guid/icon", .chatRemoveGroupIcon, scope: .chatsWrite, requires: .privateAPI,
        input: ChatRemoveGroupIconInput.input,
        message: "Successfully removed group chat icon!"),
      // GET icon needs no helper: it reads the attachment off disk.
      .init(.get, ":guid/icon", .chatGroupIcon, scope: .attachmentsRead, response: .chatGroupIcon),

      // Two path params. Must precede the bare `:guid` routes below.
      .init(
        .delete, ":guid/:messageGuid", .chatDeleteMessage,
        scope: .chatsWrite, requires: .privateAPI, input: ChatDeleteMessageInput.input),

      .init(
        .put, ":guid", .chatUpdate, scope: .chatsWrite, requires: .privateAPI,
        input: ChatUpdateInput.input),
      .init(.get, ":guid", .chatFind, input: ChatFindInput.input),
      .init(
        .delete, ":guid", .chatDelete, scope: .chatsWrite, requires: .privateAPI,
        input: ChatDeleteInput.input,
        message: "Successfully deleted chat!"),
    ])

  // MARK: Message

  static let message = RouteGroup(
    "Message", prefix: "message",
    routes: [
      // No .privateAPI on the send routes: AppleScript is the fallback and it is a
      // supported configuration, not a degraded one.
      .init(
        .post, "text", .messageSendText, scope: .messagesWrite, requires: .chatDatabase,
        input: MessageSendTextInput.input, message: "Message sent!"),
      .init(
        .post, "attachment", .messageSendAttachment, scope: .messagesWrite, requires: .chatDatabase,
        body: .file, input: MessageSendAttachmentInput.input,
        message: "Attachment sent!"),
      .init(
        .post, "attachment/chunk", .messageSendAttachmentChunk, scope: .messagesWrite,
        body: .file, input: MessageSendAttachmentChunkInput.input,
        message: "Attachment sent!"),
      .init(
        .post, "multipart", .messageSendMultipart, scope: .messagesWrite, requires: .chatDatabase,
        input: MessageSendMultipartInput.input, message: "Message sent!"),

      .init(
        .post, "react", .messageReact, scope: .messagesWrite,
        requires: [.privateAPI, .chatDatabase], input: MessageReactInput.input,
        message: "Reaction sent!"),

      .init(.get, "count", .messageCount, requires: .chatDatabase, input: MessageCountInput.input),
      .init(
        .get, "count/updated", .messageCountUpdated, requires: .chatDatabase,
        input: MessageCountUpdatedInput.input),
      .init(
        .get, "count/me", .messageSentCount, requires: .chatDatabase,
        input: MessageSentCountInput.input),
      .init(
        .post, "query", .messageQuery, requires: .chatDatabase, input: MessageQueryInput.input,
        message: "Successfully fetched messages!"),

      // Scheduled messages live under /message even though they are their own subsystem.
      .init(.get, "schedule", .scheduleList, input: ScheduleListInput.input),
      .init(
        .post, "schedule", .scheduleCreate, scope: .messagesWrite,
        input: ScheduleCreateInput.input,
        message: "Successfully created new scheduled message!"),
      .init(.get, "schedule/:id", .scheduleFind),
      .init(
        .put, "schedule/:id", .scheduleUpdate, scope: .messagesWrite,
        input: ScheduleUpdateInput.input,
        message: "Successfully updated the scheduled message!"),
      .init(
        .delete, "schedule/:id", .scheduleDelete, scope: .messagesWrite,
        input: ScheduleDeleteInput.input,
        message: "Successfully deleted scheduled message!"),

      .init(.get, ":guid", .messageFind, requires: .chatDatabase, input: MessageFindInput.input),
      // Edit and unsend check the helper inside the handler rather than via middleware,
      // because they also gate on macOS version and want a different message.
      .init(
        .post, ":guid/edit", .messageEdit, scope: .messagesWrite, requires: .chatDatabase,
        input: MessageEditInput.input,
        message: "Message edited!"),
      .init(
        .post, ":guid/unsend", .messageUnsend, scope: .messagesWrite, requires: .chatDatabase,
        input: MessageUnsendInput.input,
        message: "Message unsent!"),
      .init(
        .post, ":guid/notify", .messageNotify, scope: .messagesWrite,
        requires: [.privateAPI, .chatDatabase], input: MessageNotifyInput.input),
      .init(
        .get, ":guid/embedded-media", .messageEmbeddedMedia,
        scope: .attachmentsRead, requires: [.privateAPI, .chatDatabase],
        input: MessageEmbeddedMediaInput.input, response: .messageEmbeddedMedia),
    ])

  // MARK: Handle

  static let handle = RouteGroup(
    "Handle", prefix: "handle", requires: .chatDatabase,
    routes: [
      .init(.get, "count", .handleCount),
      .init(.post, "query", .handleQuery, input: HandleQueryInput.input),
      .init(
        .get, "availability/imessage", .handleIMessageAvailability, requires: .privateAPI,
        input: HandleIMessageAvailabilityInput.input),
      // FaceTime availability does not need the helper; iMessage availability does.
      .init(
        .get, "availability/facetime", .handleFaceTimeAvailability,
        input: HandleFaceTimeAvailabilityInput.input),
      .init(.get, ":guid", .handleFind, input: HandleFindInput.input),
      .init(.get, ":guid/focus", .handleFocusStatus, input: HandleFocusStatusInput.input),
    ])

  // MARK: FaceTime
  //
  // The whole group requires the helper and the FaceTime Private API switch, declared once at
  // group level. The switch answers 403 with its own reason until it is on, which tells a
  // client what to turn on.

  static let faceTime = RouteGroup(
    "FaceTime", prefix: "facetime", requires: .privateAPI, requiring: [.faceTime],
    routes: [
      .init(
        .post, "session", .facetimeNewSession, scope: .chatsWrite,
        input: FacetimeNewSessionInput.input),
      .init(
        .post, "answer/:call_uuid", .facetimeAnswer, scope: .chatsWrite,
        input: FacetimeAnswerInput.input),
      // Returns 201 "No Data", not 200. Asserted by the parity harness.
      .init(
        .post, "leave/:call_uuid", .facetimeLeave, scope: .chatsWrite,
        input: FacetimeLeaveInput.input, response: .facetimeLeave),
    ])

  // MARK: Contact
  //
  // The ordering trap. `PUT :id` before `GET external/:externalId` is what the Node table
  // does, and `DELETE :id` before `DELETE ""`.
  //
  // No `.chatDatabase`, deliberately: the handlers read only `app.db` and the address book
  // (`ContactHandlers`), and the reference answers these routes on a server without Full
  // Disk Access, so this one does too. Declaring it would refuse a contact read with a 503
  // for a permission contacts do not need. A Contacts permission the Mac has not granted is
  // a separate answer, the contact interface's, and this group does not change it.

  static let contact = RouteGroup(
    "Contact", prefix: "contact",
    routes: [
      .init(.get, "", .contactList, input: ContactListInput.input),
      .init(.post, "", .contactCreate, scope: .serverAdmin, input: ContactCreateInput.input),
      .init(.put, "", .contactUpdate, scope: .serverAdmin, input: ContactUpdateInput.input),
      .init(.put, ":id", .contactUpdate, scope: .serverAdmin, input: ContactUpdateInput.input),
      .init(
        .get, "external/:externalId", .contactFindByExternalID,
        input: ContactFindByExternalIDInput.input),
      .init(.delete, ":id", .contactDelete, scope: .serverAdmin, input: ContactDeleteInput.input),
      .init(.delete, "", .contactDelete, scope: .serverAdmin, input: ContactDeleteInput.input),
      .init(.post, "query", .contactQuery, input: ContactQueryInput.input),
      .init(
        .post, "import/vcf", .contactImportVCF, scope: .serverAdmin,
        input: ContactImportVCFInput.input),
    ])

  // MARK: Backup

  static let backup = RouteGroup(
    "Backup", prefix: "backup",
    routes: [
      .init(
        .get, "theme", .backupGetTheme, input: BackupGetThemeInput.input,
        message: "Successfully fetched theme(s)!"),
      .init(
        .post, "theme", .backupCreateTheme, scope: .serverAdmin,
        input: BackupCreateThemeInput.input,
        message: "Successfully saved theme!"),
      .init(
        .delete, "theme", .backupDeleteTheme, scope: .serverAdmin,
        input: BackupDeleteThemeInput.input,
        message: "Successfully deleted theme!"),
      .init(
        .get, "settings", .backupGetSettings, input: BackupGetSettingsInput.input,
        message: "Successfully fetched settings!"),
      .init(
        .post, "settings", .backupCreateSettings, scope: .serverAdmin,
        input: BackupCreateSettingsInput.input,
        message: "Successfully saved settings!"),
      .init(
        .delete, "settings", .backupDeleteSettings, scope: .serverAdmin,
        input: BackupDeleteSettingsInput.input,
        message: "Successfully deleted settings!"),
    ])

  // MARK: Webhooks

  static let webhook = RouteGroup(
    "Webhooks", prefix: "webhook",
    routes: [
      .init(
        .get, "", .webhookList, scope: .serverAdmin, input: WebhookListInput.input,
        message: "Successfully fetched webhooks!"),
      .init(
        .post, "", .webhookCreate, scope: .serverAdmin, input: WebhookCreateInput.input,
        message: "Successfully created webhook!"),
      .init(
        .delete, ":id", .webhookDelete, scope: .serverAdmin, input: WebhookDeleteInput.input,
        message: "Successfully deleted webhook!"),
    ])
}
