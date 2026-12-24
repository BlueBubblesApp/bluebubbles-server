//  NewContactForm
//  The Add Contact sheet's fields, and the draft they make.
//
//  A contact added here is stored as a client's upload is (`source: .local`), so it is served
//  to clients beside the address book and Delete Client Contacts removes it with the rest. The
//  rules are the server's own (`ContactWriter`): at least one name, and at least one phone
//  number or email address. They are checked here too so the Add button says what is missing
//  before it is pressed, rather than a refusal arriving after.
//
//  Several numbers or addresses go in one field each, separated by commas or new lines, which
//  is how one is pasted out of another app.

import BBInterfaces
import Foundation

package struct NewContactForm: Equatable, Sendable {

  package var firstName = ""
  package var lastName = ""
  package var displayName = ""
  package var phoneNumbers = ""
  package var emailAddresses = ""

  package init() {}

  /// What has to be filled in before the contact can be added, or nil when nothing is.
  package var missing: String? {
    if draftNames.allSatisfy({ $0 == nil }) {
      return "Enter a first, last or display name."
    }
    if Self.entries(phoneNumbers).isEmpty && Self.entries(emailAddresses).isEmpty {
      return "Enter at least one phone number or email address."
    }
    return nil
  }

  /// The draft the server stores, or nil while something is missing.
  package var draft: ContactInterface.ContactDraft? {
    guard missing == nil else { return nil }
    let names = draftNames
    return ContactInterface.ContactDraft(
      firstName: names[0], lastName: names[1], displayName: names[2],
      phoneNumbers: Self.entries(phoneNumbers), emailAddresses: Self.entries(emailAddresses))
  }

  /// First, last and display name, each nil when blank.
  private var draftNames: [String?] {
    [firstName, lastName, displayName].map { name in
      let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }
  }

  /// One field's entries: split on commas and new lines, trimmed, blanks dropped.
  static func entries(_ field: String) -> [String] {
    field.split(whereSeparator: { $0 == "," || $0.isNewline })
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
  }
}
