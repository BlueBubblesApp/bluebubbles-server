//  ContactAddSheet
//  Adds one contact by hand, stored as a client's upload is.
//
//  What has to be filled in, and the draft it makes, is `NewContactForm`; the write and what it
//  says afterwards is `ContactsPageModel.addContact`. The sheet stays open on a refusal, with
//  the server's reason under the buttons, so nothing typed is lost.

import BBInterfaces
import BlueBubblesAppCore
import SwiftUI

struct ContactAddSheet: View {

  let page: ContactsPageModel
  let onDone: () -> Void

  @State private var form = NewContactForm()

  var body: some View {
    SheetScaffold(
      title: "Add Contact",
      subtitle: "Served to clients beside your address book, and removed with the other "
        + "client contacts by Delete Client Contacts.",
      confirmTitle: "Add",
      isConfirmEnabled: form.draft != nil && !page.screen.isPerforming,
      error: page.screen.lastActionError,
      size: .detail,
      confirm: add
    ) {
      SettingsSection("Name") {
        field("First name", text: $form.firstName)
        SettingsDivider()
        field("Last name", text: $form.lastName)
        SettingsDivider()
        field("Display name", text: $form.displayName)
      }
      SettingsSection(
        "Addresses", subtitle: "Separate several with commas or put each on its own line."
      ) {
        field("Phone numbers", text: $form.phoneNumbers)
        SettingsDivider()
        field("Email addresses", text: $form.emailAddresses)
      }
      // What Add is waiting for, said rather than left to a disabled button.
      if let missing = form.missing {
        Text(missing)
          .font(.callout)
          .foregroundStyle(.secondary)
      }
    }
  }

  /// Closes only on success, so a refused contact keeps what was typed.
  private func add() async {
    guard let draft = form.draft else { return }
    if await page.addContact(draft) { onDone() }
  }

  private func field(_ title: String, text: Binding<String>) -> some View {
    SettingsWideRow(title: title) {
      TextField(title, text: text, axis: .vertical)
        .textFieldStyle(.roundedBorder)
        .lineLimit(1...4)
    }
  }
}
