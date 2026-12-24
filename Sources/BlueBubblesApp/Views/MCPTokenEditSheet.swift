//  MCPTokenEditSheet
//  Changing an existing access token: what it may do, and which chats it may use.
//
//  The same two sections the New Token sheet draws (`MCPGrantsSection`,
//  `MCPChatAllowlistSection`), opened on what the token has. Saving changes the row and not
//  the token, so the assistant keeps working with the configuration it has; the change is in
//  force on its next request. The sequence is `MCPTokenEdit`'s, and the sheet closes itself
//  once the save is stored.

import BBAuth
import BBInterfaces
import BlueBubblesAppCore
import SwiftUI

struct MCPTokenEditSheet: View {

  let model: AppModel
  /// Whether the service's Allow Sending switch is on, for the note under the send grant.
  let isSendingAllowed: Bool

  @BuiltOnce private var edit: MCPTokenEdit
  @BuiltOnce private var picker: ConversationPickerModel
  @Environment(\.dismiss) private var dismiss

  init(model: AppModel, client: MCPClientRecord, isSendingAllowed: Bool) {
    self.model = model
    self.isSendingAllowed = isSendingAllowed
    _edit = BuiltOnce(wrappedValue: model.pages.mcpTokenEdit(for: client))
    _picker = BuiltOnce(wrappedValue: model.pages.conversationPicker(listsSelfFirst: true))
  }

  var body: some View {
    SheetScaffold(
      title: "Edit \u{201C}\(edit.clientName)\u{201D}",
      subtitle: "The token stays the same, so the assistant needs no new configuration.",
      confirmTitle: "Save",
      isConfirmEnabled: edit.canSave,
      error: edit.runner.failure,
      confirm: save
    ) {
      MCPGrantsSection(
        allowsContacts: $edit.draft.allowsContacts,
        allowsAttachments: $edit.draft.allowsAttachments,
        allowsSending: $edit.draft.allowsSending,
        allowsManagingChats: $edit.draft.allowsManagingChats, isSendingAllowed: isSendingAllowed,
        restrictsChats: edit.draft.allowlist.restrictsChats)
      MCPChatAllowlistSection(
        draft: $edit.draft.allowlist, picker: picker, isServerRunning: model.phase.isRunning)
    }
  }

  private func save() async {
    await edit.save()
    if edit.isSaved { dismiss() }
  }
}
