//  MCPGrantsSection
//  What an access token may do: reading, which every token has, and the grants beyond
//  it.
//
//  One section for both sheets that set them, New Token and Edit, so a grant reads the same
//  whether it is given at creation or later. The send grant's note says whether the service's
//  Allow Sending switch is on, because the grant does nothing without it
//  (`MCPTokenDraft.sendingNote`).

import BBCore
import BlueBubblesAppCore
import SwiftUI

struct MCPGrantsSection: View {

  @Binding var allowsContacts: Bool
  @Binding var allowsAttachments: Bool
  @Binding var allowsSending: Bool
  @Binding var allowsManagingChats: Bool
  /// Whether the service's Allow Sending switch is on, for the notes under the grants that need it.
  let isSendingAllowed: Bool
  /// Whether the token is kept to chosen chats, which decides what managing chats can mean.
  let restrictsChats: Bool

  var body: some View {
    SettingsSection("What It May Do", subtitle: "Give a token only what its assistant needs.") {
      SettingsRow(title: MCPGrant.read.label, help: "Every token has this.") {
        Toggle("", isOn: .constant(true))
          .labelsHidden().disabled(true)
      }
      SettingsDivider()
      SettingsRow(title: MCPGrant.contacts.label, help: "Names and addresses from Contacts.") {
        Toggle("", isOn: $allowsContacts)
          .labelsHidden()
      }
      SettingsDivider()
      SettingsRow(
        title: MCPGrant.attachments.label,
        help: "The photos and files themselves. Without this it sees only that one was sent."
      ) {
        Toggle("", isOn: $allowsAttachments)
          .labelsHidden()
      }
      SettingsDivider()
      SettingsRow(
        title: MCPGrant.send.label,
        help: MCPTokenDraft.sendingNote(isSendingAllowed: isSendingAllowed)
      ) {
        Toggle("", isOn: $allowsSending)
          .labelsHidden()
      }
      SettingsDivider()
      SettingsRow(
        title: MCPGrant.chats.label,
        help: MCPTokenDraft.managingChatsNote(
          isSendingAllowed: isSendingAllowed, restrictsChats: restrictsChats)
      ) {
        Toggle("", isOn: $allowsManagingChats)
          .labelsHidden()
      }
    }
  }
}
