//  HandlerIDs
//  Every handler identifier, declared once.
//
//  `HandlerID` is deliberately NOT `ExpressibleByStringLiteral`. With that conformance the
//  route table writes `"message.query"` and the controller registers `"message.query"` with
//  nothing connecting the two: a typo on either side compiles cleanly and produces a route
//  with no controller, caught, but at MOUNT time, by `HandlerRegistry.missing(for:)`, and
//  only for the half that the table names. A handler registered under a misspelling nothing
//  references is simply never called.
//
//  Declaring them here as plain values moves that to the compiler. The route table still imports nothing from the controllers: these are plain
//  values in this module, so it remains the pure description that a test can read without
//  standing up a server, which is the property the string form was protecting.
//
//  The RAW VALUES are a client contract and must never change: they key `SuccessMessages`,
//  the OpenAPI query-parameter table, and the parity fixtures. Renaming a constant is free;
//  changing the string it holds is not.
//
//  Declared here rather than on each route's `<Handler>Input` enum, which is named from the
//  same raw value: a handler that reads nothing from its request has no input to carry its
//  id. `RouteInputTests` holds the two names to each other where both exist.
//
//  See `docs/agents/api.md`.

extension HandlerID {

  // MARK: - attachment
  package static let attachmentBlurhash = HandlerID("attachment.blurhash")
  package static let attachmentCount = HandlerID("attachment.count")
  package static let attachmentDownload = HandlerID("attachment.download")
  package static let attachmentDownloadLive = HandlerID("attachment.downloadLive")
  package static let attachmentFind = HandlerID("attachment.find")
  package static let attachmentForceDownload = HandlerID("attachment.forceDownload")
  package static let attachmentUpload = HandlerID("attachment.upload")

  // MARK: - auth
  package static let authRegister = HandlerID("auth.register")
  package static let authRevoke = HandlerID("auth.revoke")
  package static let authRotate = HandlerID("auth.rotate")
  package static let authToken = HandlerID("auth.token")

  // MARK: - backup
  package static let backupCreateSettings = HandlerID("backup.createSettings")
  package static let backupCreateTheme = HandlerID("backup.createTheme")
  package static let backupDeleteSettings = HandlerID("backup.deleteSettings")
  package static let backupDeleteTheme = HandlerID("backup.deleteTheme")
  package static let backupGetSettings = HandlerID("backup.getSettings")
  package static let backupGetTheme = HandlerID("backup.getTheme")

  // MARK: - chat
  package static let chatAddParticipant = HandlerID("chat.addParticipant")
  package static let chatBackground = HandlerID("chat.background")
  package static let chatBackgroundInfo = HandlerID("chat.backgroundInfo")
  package static let chatClearHistory = HandlerID("chat.clearHistory")
  package static let chatCount = HandlerID("chat.count")
  package static let chatCreate = HandlerID("chat.create")
  package static let chatDelete = HandlerID("chat.delete")
  package static let chatDeleteMessage = HandlerID("chat.deleteMessage")
  package static let chatFetchBackground = HandlerID("chat.fetchBackground")
  package static let chatFilterState = HandlerID("chat.filterState")
  package static let chatPresentationState = HandlerID("chat.presentationState")
  package static let chatFind = HandlerID("chat.find")
  package static let chatGroupIcon = HandlerID("chat.groupIcon")
  package static let chatLeave = HandlerID("chat.leave")
  package static let chatMarkKnown = HandlerID("chat.markKnown")
  package static let chatMarkRead = HandlerID("chat.markRead")
  package static let chatMarkSpam = HandlerID("chat.markSpam")
  package static let chatMarkUnread = HandlerID("chat.markUnread")
  package static let chatMessages = HandlerID("chat.messages")
  package static let chatMute = HandlerID("chat.mute")
  package static let chatMuteState = HandlerID("chat.muteState")
  package static let chatPin = HandlerID("chat.pin")
  package static let chatPinned = HandlerID("chat.pinned")
  package static let chatQuery = HandlerID("chat.query")
  package static let chatRemoveGroupIcon = HandlerID("chat.removeGroupIcon")
  package static let chatRemoveParticipant = HandlerID("chat.removeParticipant")
  package static let chatReportJunk = HandlerID("chat.reportJunk")
  package static let chatSetFilter = HandlerID("chat.setFilter")
  package static let chatSetGroupIcon = HandlerID("chat.setGroupIcon")
  package static let chatShareContact = HandlerID("chat.shareContact")
  package static let chatDeclineContactSharing = HandlerID("chat.declineContactSharing")
  package static let chatShouldShareContact = HandlerID("chat.shouldShareContact")
  package static let chatStartTyping = HandlerID("chat.startTyping")
  package static let chatStopTyping = HandlerID("chat.stopTyping")
  package static let chatTypingStatus = HandlerID("chat.typingStatus")
  package static let chatUnmute = HandlerID("chat.unmute")
  package static let chatUnpin = HandlerID("chat.unpin")
  package static let chatUpdate = HandlerID("chat.update")

  // MARK: - contact
  package static let contactAvatar = HandlerID("contact.avatar")
  package static let contactAvatarDelete = HandlerID("contact.avatarDelete")
  package static let contactAvatarUpload = HandlerID("contact.avatarUpload")
  package static let contactCreate = HandlerID("contact.create")
  package static let contactDelete = HandlerID("contact.delete")
  package static let contactFindByExternalID = HandlerID("contact.findByExternalID")
  package static let contactImportVCF = HandlerID("contact.importVCF")
  package static let contactList = HandlerID("contact.list")
  package static let contactListV2 = HandlerID("contact.listV2")
  package static let contactQuery = HandlerID("contact.query")
  package static let contactUpdate = HandlerID("contact.update")

  // MARK: - facetime
  package static let facetimeAdmit = HandlerID("facetime.admit")
  package static let facetimeAnswer = HandlerID("facetime.answer")
  package static let facetimeCall = HandlerID("facetime.call")
  package static let facetimeCleanup = HandlerID("facetime.cleanup")
  package static let facetimeDebug = HandlerID("facetime.debug")
  package static let facetimeDismissAlert = HandlerID("facetime.dismissAlert")
  package static let facetimeGenerateLink = HandlerID("facetime.generateLink")
  package static let facetimeHandoff = HandlerID("facetime.handoff")
  package static let facetimeInvalidateLinks = HandlerID("facetime.invalidateLinks")
  package static let facetimeLeave = HandlerID("facetime.leave")
  package static let facetimeLeaveCall = HandlerID("facetime.leaveCall")
  package static let facetimeMembers = HandlerID("facetime.members")
  package static let facetimeNewSession = HandlerID("facetime.newSession")
  package static let facetimeRecents = HandlerID("facetime.recents")
  package static let facetimeRestart = HandlerID("facetime.restart")
  package static let facetimeWindows = HandlerID("facetime.windows")

  // MARK: - fcm
  package static let fcmClientConfig = HandlerID("fcm.clientConfig")
  package static let fcmRegisterDevice = HandlerID("fcm.registerDevice")

  // MARK: - findmy
  package static let findmyDevices = HandlerID("findmy.devices")
  package static let findmyFriends = HandlerID("findmy.friends")
  package static let findmyRefreshDevices = HandlerID("findmy.refreshDevices")
  package static let findmyRefreshFriend = HandlerID("findmy.refreshFriend")
  package static let findmyRefreshFriends = HandlerID("findmy.refreshFriends")
  package static let findmyRequestShare = HandlerID("findmy.requestShare")
  package static let findmyStartSharing = HandlerID("findmy.startSharing")
  package static let findmyStatus = HandlerID("findmy.status")
  package static let findmyStopSharing = HandlerID("findmy.stopSharing")

  // MARK: - general
  package static let generalPing = HandlerID("general.ping")

  // MARK: - handle
  package static let handleCount = HandlerID("handle.count")
  package static let handleFaceTimeAvailability = HandlerID("handle.faceTimeAvailability")
  package static let handleFind = HandlerID("handle.find")
  package static let handleFocusStatus = HandlerID("handle.focusStatus")
  package static let handleIMessageAvailability = HandlerID("handle.iMessageAvailability")
  package static let handleQuery = HandlerID("handle.query")

  // MARK: - icloud
  package static let icloudAccountInfo = HandlerID("icloud.accountInfo")
  package static let icloudChangeAlias = HandlerID("icloud.changeAlias")
  package static let icloudContactCard = HandlerID("icloud.contactCard")
  package static let icloudContactCardV2 = HandlerID("icloud.contactCardV2")
  package static let icloudSyncState = HandlerID("icloud.syncState")
  package static let icloudStartSync = HandlerID("icloud.startSync")

  // MARK: - mac
  package static let macLock = HandlerID("mac.lock")
  package static let macRestartMessages = HandlerID("mac.restartMessages")

  // MARK: - message
  package static let messageCount = HandlerID("message.count")
  package static let messageCountUpdated = HandlerID("message.countUpdated")
  package static let messageEdit = HandlerID("message.edit")
  package static let messageEmbeddedMedia = HandlerID("message.embeddedMedia")
  package static let messageFind = HandlerID("message.find")
  package static let messageHydrate = HandlerID("message.hydrate")
  package static let messageNotify = HandlerID("message.notify")
  package static let messageQuery = HandlerID("message.query")
  package static let messageReact = HandlerID("message.react")
  package static let messageSendAttachment = HandlerID("message.sendAttachment")
  package static let messageSendAttachmentChunk = HandlerID("message.sendAttachmentChunk")
  package static let messageSendMultipart = HandlerID("message.sendMultipart")
  package static let messageSendSticker = HandlerID("message.sendSticker")
  package static let stickerList = HandlerID("sticker.list")
  package static let stickerDetail = HandlerID("sticker.detail")
  package static let stickerImage = HandlerID("sticker.image")
  package static let stickerSave = HandlerID("sticker.save")
  package static let stickerDelete = HandlerID("sticker.delete")
  package static let genmojiStatus = HandlerID("genmoji.status")
  package static let genmojiCreate = HandlerID("genmoji.create")
  package static let genmojiLibrary = HandlerID("genmoji.library")
  package static let genmojiLibraryImage = HandlerID("genmoji.libraryImage")
  package static let genmojiLibraryImages = HandlerID("genmoji.libraryImages")
  package static let genmojiLibraryDelete = HandlerID("genmoji.libraryDelete")
  package static let messageSendLater = HandlerID("message.sendLater")
  package static let messageCancelScheduled = HandlerID("message.cancelScheduled")
  package static let messagePendingScheduled = HandlerID("message.pendingScheduled")
  package static let messageReschedule = HandlerID("message.reschedule")
  package static let messageSendScheduledNow = HandlerID("message.sendScheduledNow")
  package static let messageAppPayload = HandlerID("message.appPayload")
  package static let messageSendApp = HandlerID("message.sendApp")
  package static let messageSendGamePigeon = HandlerID("message.sendGamePigeon")
  package static let messagePoll = HandlerID("message.poll")
  package static let messageCreatePoll = HandlerID("message.createPoll")
  package static let messageVotePoll = HandlerID("message.votePoll")
  package static let messageAddPollOption = HandlerID("message.addPollOption")
  package static let messageSendText = HandlerID("message.sendText")
  package static let messageSentCount = HandlerID("message.sentCount")
  package static let messageUnsend = HandlerID("message.unsend")

  // MARK: - mcp
  package static let mcpEndpoint = HandlerID("mcp.endpoint")
  package static let mcpMethodNotAllowed = HandlerID("mcp.methodNotAllowed")

  // MARK: - schedule
  package static let scheduleCreate = HandlerID("schedule.create")
  package static let scheduleDelete = HandlerID("schedule.delete")
  package static let scheduleFind = HandlerID("schedule.find")
  package static let scheduleList = HandlerID("schedule.list")
  package static let scheduleUpdate = HandlerID("schedule.update")

  // MARK: - security
  package static let securityAllow = HandlerID("security.allow")
  package static let securityClearBlocked = HandlerID("security.clearBlocked")
  package static let securityDisallow = HandlerID("security.disallow")
  package static let securityListAllowed = HandlerID("security.listAllowed")
  package static let securityListBlocked = HandlerID("security.listBlocked")
  package static let securityRecentFailures = HandlerID("security.recentFailures")
  package static let securityUnblock = HandlerID("security.unblock")

  // MARK: - server
  package static let serverAlerts = HandlerID("server.alerts")
  package static let serverAlertsV2 = HandlerID("server.alertsV2")
  package static let serverSubscription = HandlerID("server.subscription")
  package static let serverCapabilities = HandlerID("server.capabilities")
  package static let serverCheckUpdate = HandlerID("server.checkUpdate")
  package static let serverInfo = HandlerID("server.info")
  package static let serverInstallUpdate = HandlerID("server.installUpdate")
  package static let serverLogs = HandlerID("server.logs")
  package static let serverMarkAlertRead = HandlerID("server.markAlertRead")
  package static let serverMarkAlertReadV2 = HandlerID("server.markAlertReadV2")
  package static let serverRestartAll = HandlerID("server.restartAll")
  package static let serverRestartServices = HandlerID("server.restartServices")
  package static let serverStatMedia = HandlerID("server.statMedia")
  package static let serverStatMediaByChat = HandlerID("server.statMediaByChat")
  package static let serverStatTotals = HandlerID("server.statTotals")

  // MARK: - ui
  package static let uiIndex = HandlerID("ui.index")

  // MARK: - webhook
  package static let webhookCreate = HandlerID("webhook.create")
  package static let webhookDelete = HandlerID("webhook.delete")
  package static let webhookList = HandlerID("webhook.list")
  package static let webhookUpdate = HandlerID("webhook.update")
}
