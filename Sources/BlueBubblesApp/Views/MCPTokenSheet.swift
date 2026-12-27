//  MCPTokenSheet
//  Creating an MCP access token: what it is called, what it may do, how long it lasts, and
//  which chats it may use. Then the token, once.
//
//  Two sheets in one presentation, because they are two different kinds: the first edits a
//  draft and has a Cancel, the second shows something that already happened and has only
//  Done. What the draft becomes is `MCPTokenDraft`'s; the sequence is `MCPTokenCreation`'s.
//
//  The grants and chats sections are `MCPGrantsSection` and `MCPChatAllowlistSection`, the
//  ones the Edit sheet draws to change a token that already exists.

import BBAuth
import BBCore
import BBInterfaces
import BlueBubblesAppCore
import SwiftUI

struct MCPTokenSheet: View {

  let model: AppModel
  /// Whether the service's Allow Sending switch is on, for the note under the send grant.
  let isSendingAllowed: Bool

  @BuiltOnce private var creation: MCPTokenCreation
  /// The conversations the allowlist is ticked from. A read of its own, so a list that could
  /// not be read says so and is never an empty list.
  @BuiltOnce private var picker: ConversationPickerModel

  init(model: AppModel, isSendingAllowed: Bool) {
    self.model = model
    self.isSendingAllowed = isSendingAllowed
    _creation = BuiltOnce(wrappedValue: model.pages.mcpTokenCreation())
    _picker = BuiltOnce(wrappedValue: model.pages.conversationPicker(listsSelfFirst: true))
  }

  var body: some View {
    if creation.minted == nil {
      SheetScaffold(
        title: "New Access Token",
        subtitle: "One token per assistant, so each can be revoked on its own.",
        confirmTitle: "Create Token",
        isConfirmEnabled: creation.canCreate,
        error: creation.runner.failure,
        confirm: creation.create
      ) {
        nameSection
        MCPGrantsSection(
          allowsContacts: $creation.draft.allowsContacts,
          allowsAttachments: $creation.draft.allowsAttachments,
          allowsSending: $creation.draft.allowsSending,
          allowsManagingChats: $creation.draft.allowsManagingChats,
          isSendingAllowed: isSendingAllowed,
          restrictsChats: creation.draft.allowlist.restrictsChats)
        MCPChatAllowlistSection(
          draft: $creation.draft.allowlist, picker: picker,
          isServerRunning: model.phase.isRunning)
      }
    } else {
      SheetScaffold(
        title: "Access Token Created",
        subtitle: "Give it to the assistant now. It is not shown again."
      ) {
        MCPConnectGuide(
          creation: creation, pages: model.pages, clients: model.mcpClients,
          settings: model.settings, port: model.serviceState.clientAddress.port)
      }
    }
  }

  // MARK: - Sections

  private var nameSection: some View {
    SettingsSection("Token") {
      SettingsRow(title: "Name", help: "The assistant that will use it, so you can tell it apart.")
      {
        TextField("Claude Code", text: $creation.draft.name)
          .textFieldStyle(.roundedBorder)
      }
      SettingsDivider()
      SettingsRow(
        title: "Lifetime",
        help: "It stops working on its own after this long. You can revoke it sooner."
      ) {
        Picker("Lifetime", selection: $creation.draft.lifetime) {
          ForEach(MCPTokenLifetimeChoice.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden()
      }
    }
  }
}
