//  MCPTokenSheet
//  Creating an MCP access token: what it is called, what it may do, how long it lasts, and
//  which chats it may send to. Then the token, once.
//
//  Two sheets in one presentation, because they are two different kinds: the first edits a
//  draft and has a Cancel, the second shows something that already happened and has only
//  Done. What the draft becomes is `MCPTokenDraft`'s; the sequence is `MCPTokenCreation`'s.
//
//  The chat list is the scheduling sheet's: `ConversationPicker` over a
//  `ConversationPickerModel`, labeled with contact names the same way and saying the same
//  thing when there is nothing to show, with a tick box per row in place of a single
//  selection.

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
    _picker = BuiltOnce(wrappedValue: model.pages.conversationPicker())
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
        grantsSection
        chatsSection
      }
    } else {
      SheetScaffold(
        title: "Access Token Created",
        subtitle: "Give it to the assistant now. It is not shown again."
      ) {
        MCPTokenReveal(creation: creation, port: model.serviceState.clientAddress.port)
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

  private var grantsSection: some View {
    SettingsSection("What It May Do", subtitle: "Give a token only what its assistant needs.") {
      SettingsRow(title: MCPGrant.read.label, help: "Every token has this.") {
        Toggle(MCPGrant.read.label, isOn: .constant(true))
          .labelsHidden().disabled(true)
      }
      SettingsDivider()
      SettingsRow(title: MCPGrant.contacts.label, help: "Names and addresses from Contacts.") {
        Toggle(MCPGrant.contacts.label, isOn: $creation.draft.allowsContacts)
          .labelsHidden()
      }
      SettingsDivider()
      SettingsRow(
        title: MCPGrant.send.label,
        help: MCPTokenDraft.sendingNote(isSendingAllowed: isSendingAllowed)
      ) {
        Toggle(MCPGrant.send.label, isOn: $creation.draft.allowsSending)
          .labelsHidden()
      }
    }
  }

  private var chatsSection: some View {
    SettingsSection(
      "Chats It May Send To",
      subtitle: "Reading is not limited by this. A request from beyond your local network "
        + "can send only to chats listed here."
    ) {
      SettingsRow(
        title: "Only These Chats",
        help: "Off, the token may send to any existing chat from this Mac and your local "
          + "network."
      ) {
        Toggle("Only These Chats", isOn: $creation.draft.restrictsChats)
          .labelsHidden()
      }
      if creation.draft.restrictsChats {
        SettingsDivider()
        SettingsWideRow(title: "Chats") {
          ConversationPicker(
            picker: picker, selection: .ticked($creation.draft.chats),
            isServerRunning: model.phase.isRunning)
          Text(selectionSummary)
            .font(.callout).foregroundStyle(.secondary)
        }
      }
    }
  }

  private var selectionSummary: String {
    let count = creation.draft.chats.count
    return count == 0
      ? "Nothing is ticked, so this token could not send to any chat."
      : "\(count.counted("chat")) ticked."
  }
}
