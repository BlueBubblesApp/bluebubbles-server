//  PageModels
//  Every page model a view builds, wired to the app model's doors in one place.
//
//  A page model takes DOORS (closures, or a protocol a test can fake) so a test drives its
//  sequence without a server. Who opens each door was decided in each view's initializer,
//  twenty times, each a little differently: closures over `model.messaging`, a
//  `static func read(_ model: AppModel)` on the view, a concrete `SettingsModel`. This is the
//  one place that knows which part of `AppModel` answers each door, so the wiring is read in
//  one file and asserted once (`PageModelsTests`), and a view holds the result with
//  `@BuiltOnce`, which builds it on the first read and never on a redraw.
//
//  A struct over the model, not a store: it builds, it holds nothing, and what it builds is
//  owned by the view that asked. A view that builds a child's page model is handed this rather
//  than the app model (`SecurityAdministration` building `CertificateImportView`'s).

import BBAppStore
import BBAudit
import BBAuth
import BBBuiltIns
import BBInterfaces
import BBServiceKit
import BBSettings
import BlueBubblesAppCore
import Foundation

@MainActor
struct PageModels {

  private let model: AppModel

  init(_ model: AppModel) { self.model = model }

  // MARK: - List pages

  func contacts() -> ContactsPageModel {
    ContactsPageModel(contacts: { [model] in model.messaging.contactInterface })
  }

  func auditLog() -> AuditLogPageModel {
    AuditLogPageModel { [model] query, limit, offset in
      guard let repository = model.security.auditEvents else { return nil }
      return try await repository.page(query, limit: limit, offset: offset)
    }
  }

  /// Nil until the server is running, which keeps "not started yet" out of the error path;
  /// see `ScreenModel.read`. Not `(try? …) ?? []`: a queue that cannot be read must not
  /// render as the "Nothing scheduled" empty state.
  func scheduledMessages() -> ScreenModel<[ScheduledMessage]> {
    ScreenModel { [model] in
      guard let scheduling = model.messaging.scheduling else { return nil }
      return try await scheduling.list()
    }
  }

  /// The registered endpoints, through the admin API a client uses. A list the server refused
  /// to produce and a server with none registered must not arrive as the same empty array.
  func webhooks() -> ScreenModel<[Webhook]> {
    ScreenModel { [model] in
      guard let serverAdmin = model.serverAdmin else { return nil }
      return try await serverAdmin.webhooks()
    }
  }

  /// The push registrations, from the table rather than the delivery path's view of it; see
  /// `DeliveryAccess.pushDevices`.
  func pushDevices() -> ScreenModel<[Device]> {
    ScreenModel { [model] in
      guard let devices = model.delivery.pushDevices else { return nil }
      return try await devices.all()
    }
  }

  func mcpTokens() -> ScreenModel<[MCPClientRecord]> {
    ScreenModel { [model] in try await model.mcpClients.clients() }
  }

  // MARK: - Sections and sheets

  func mcpAccessFields() -> MCPAccessFieldsModel {
    MCPAccessFieldsModel(settingsModel: model.settings)
  }

  func mcpTokenCreation() -> MCPTokenCreation {
    MCPTokenCreation { [model] in try await model.mcpClients.create($0) }
  }

  /// The connect panel beside a new token: its row read through the token list's door, and
  /// this Mac's apps through `MCPConnectApps`.
  func mcpConnectGuide() -> MCPConnectGuideModel {
    MCPConnectGuideModel(
      settings: model.settings,
      doors: MCPConnectApps.doors { [model] id in
        try await model.mcpClients.clients()?.first { $0.id == id }
      })
  }

  func mcpTokenEdit(for client: MCPClientRecord) -> MCPTokenEdit {
    MCPTokenEdit(client: client) { [model] change, id in
      try await model.mcpClients.update(id, to: change)
    }
  }

  func conversationPicker(listsSelfFirst: Bool) -> ConversationPickerModel {
    ConversationPickerModel(doors: .conversations(on: model), listsSelfFirst: listsSelfFirst)
  }

  func onboardingSession() -> OnboardingSession {
    OnboardingSession(doors: .live(model))
  }

  func certificateImport() -> CertificateImportModel {
    CertificateImportModel(doors: .live(model))
  }

  func groupChatShortcut() -> GroupChatShortcutModel {
    GroupChatShortcutModel(
      doors: .init(
        shortcuts: { [model] in model.messaging.groupChatShortcuts },
        ownAddress: { [model] in await model.messaging.ownMessagingAddress() },
        privateAPIEnabled: { [model] in try await model.settings.get(Settings.enablePrivateAPI) }))
  }

  func guidance() -> GuidanceModel {
    GuidanceModel(
      doors: .init(
        isAvailable: { [model] in model.settings.isAvailable },
        contactCount: { [model] in try await model.messaging.contacts?.count() },
        contactsEnabled: { [model] in
          IntegrationCatalog.manifest(BuiltInManifests.ID.contacts)
            .map { model.integrations.isEnabled($0) } ?? true
        },
        privateAPIEnabled: { [model] in try await model.settings.get(Settings.enablePrivateAPI) },
        helperConnected: { [model] in await model.messaging.isHelperConnected },
        pushConfigured: { [model] in
          await model.delivery.push?.pushInterface().status().isConfigured ?? false
        }))
  }

  /// What the listener binds to and whether it serves HTTPS, read rather than followed: both
  /// are edited in the sheet the section opens, and the sheet's Done re-reads.
  func httpListener() -> ScreenModel<HTTPListenerSummary.Listener> {
    ScreenModel { [model] in
      let bindAddress = try await model.settings.get(Settings.bindAddress)
      let servesHTTPS = try await model.settings.get(Settings.useCustomCertificate)
      return HTTPListenerSummary.Listener(bindAddress: bindAddress, servesHTTPS: servesHTTPS)
    }
  }

  /// Which keychain holds the secrets, for the Security tab. Nil with no server, so the
  /// section says it is checking rather than claiming either keychain.
  func keychainStatus() -> ScreenModel<SecretStorageLocation> {
    ScreenModel { [model] in try await model.security.secretStorageLocation() }
  }

  func messageSearchStatus() -> MessageSearchStatusModel {
    MessageSearchStatusModel(
      doors: .init(
        isEnabled: { [model] in try await model.settings.get(Settings.searchIndexEnabled) },
        health: { [model] in model.serviceState.health(BuiltInManifests.ID.messageSearch) },
        index: { [model] in model.messaging.searchIndex }))
  }

  func subscription() -> SubscriptionPageModel {
    SubscriptionPageModel(
      doors: .init(
        report: { [model] in await model.subscription.report() },
        storeKey: { [model] in try await model.settings.set(Settings.licenseKey, to: $0) },
        exchange: { [model] in await model.subscription.refresh() },
        remove: { [model] in try await model.subscription.remove() }))
  }

  /// The QR code a phone scans, read when the sheet opens. The password is a door, so a
  /// server that refuses passwords or has no address is never asked for it; see `PairingCode`.
  func pairingCode() -> ScreenModel<PairingCode.Content> {
    ScreenModel { [model] in
      try await PairingCode.content(
        authMode: model.settings.get(Settings.authMode), address: model.addressToShare,
        password: { try await model.settings.secret(Settings.password) })
    }
  }

  /// The converted-attachment cache on the Advanced tab.
  func attachmentCache() -> AttachmentCacheModel {
    AttachmentCacheModel(
      doors: .init(
        usage: { [model] in
          let usage = try await model.messaging.attachmentCache.orServerNotRunning().cacheUsage()
          return .init(files: usage.files, bytes: usage.bytes)
        },
        clear: { [model] in
          let removed = try await model.messaging.attachmentCache.orServerNotRunning().clearCache()
          return .init(files: removed.files, bytes: removed.bytes)
        }))
  }

  func tailscaleOnThisMac() -> ScreenModel<TailscaleHandoff> {
    ScreenModel { [model] in await model.lookForTailscaleOnThisMac() }
  }

  // MARK: - Fields

  /// A settings row's editor; see `FieldEditor.setting(_:settingsModel:)`.
  func settingEditor(_ setting: AnySetting) -> FieldEditor<SettingBox> {
    .setting(setting, settingsModel: model.settings)
  }
}

extension AppModel {
  /// Builds the page models views hold; see `PageModels`.
  var pages: PageModels { PageModels(self) }
}
