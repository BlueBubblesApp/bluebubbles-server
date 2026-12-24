//  MCPChatAllowlistSection
//  The chats an access token may use: the switch that confines it, and the ticked list.
//
//  One section for both sheets that set it, New Token and Edit, so the words and the rule
//  they state cannot drift between creating a token and changing one. What the ticks become
//  is `MCPChatAllowlistDraft`'s.
//
//  The chat list is the scheduling sheet's: `ConversationPicker` over a
//  `ConversationPickerModel`, labeled with contact names the same way and saying the same
//  thing when there is nothing to show, with a tick box per row in place of a single
//  selection.

import BBInterfaces
import BlueBubblesAppCore
import SwiftUI

struct MCPChatAllowlistSection: View {

  @Binding var draft: MCPChatAllowlistDraft
  /// The conversations the list is ticked from. A read of its own, so a list that could not
  /// be read says so and is never an empty list.
  let picker: ConversationPickerModel
  let isServerRunning: Bool

  var body: some View {
    SettingsSection(
      "Chats It May Use",
      subtitle: "To text an assistant from your phone, choose the chat with yourself, or each of "
        + "them if you have several. A request from beyond your local network can send only to "
        + "chats listed here."
    ) {
      SettingsRow(
        title: "Only These Chats",
        help: "Off, it may read every chat, and with the send permission reply in any of them."
      ) {
        Toggle("", isOn: $draft.restrictsChats)
          .labelsHidden()
      }
      if draft.restrictsChats {
        SettingsDivider()
        SettingsWideRow(title: "Chats") {
          ConversationPicker(
            picker: picker, selection: .ticked($draft.chats), isServerRunning: isServerRunning)
          Text(draft.selectionSummary)
            .font(.callout).foregroundStyle(.secondary)
        }
        SettingsDivider()
        SettingsRow(
          title: "Limit Reading Too",
          help: "On, it sees nothing from any other chat. Off, the list limits only where it "
            + "may send."
        ) {
          Toggle("", isOn: $draft.limitsReading)
            .labelsHidden()
        }
      }
    }
  }
}
