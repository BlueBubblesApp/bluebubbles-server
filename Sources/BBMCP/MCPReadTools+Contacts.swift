//  MCPReadTools+Contacts
//  `find_contact`: a lookup in the address book, under a grant of its own.

import BBCore
import Foundation

extension MCPReadTools {

  package static let findContact = MCPTool(
    name: "find_contact",
    title: "Find a Contact",
    description: "Looks up people in the address book by name, phone number or email "
      + "address. Returns at most 10, each with a name and the addresses Messages can reach "
      + "them at.",
    inputSchema: MCPSchema.object(
      ["query": MCPSchema.string("A name, a phone number or an email address.", length: 2...100)],
      required: ["query"]),
    outputSchema: MCPSchema.object(
      [
        "contacts": MCPSchema.array(
          "The matches.",
          of: MCPSchema.object(
            [
              "name": MCPSchema.nullableString(
                "The contact's name, as a chat's participants give it. Null when the address "
                  + "book files them under a family name alone."),
              "addresses": MCPSchema.array(
                "Phone numbers and email addresses.", of: .object(["type": .string("string")])),
            ], required: ["name", "addresses"]))
      ], required: ["contacts"]),
    annotations: .read,
    grant: .contacts,
    reference: "At most 10 contacts: a name and its addresses. The name is the one every other "
      + "surface gives the contact (`ContactInterface.displayName(for:)`), so it is "
      + "null for a contact filed under a family name alone, which is still found. "
      + "Answers without Full Disk Access, where every message tool is a tool error: "
      + "contacts are not in chat.db. A tool error while the Contacts integration is "
      + "off"
  ) { arguments, context in
    let query = try arguments.requiredString("query", length: 2...100)
    let contacts = try await context.data.contacts(matching: query, limit: contactLimit)
    let page = contacts.prefix(contactLimit)
    return MCPToolOutput(
      structured: .object([
        "contacts": .array(
          page.map { contact in
            .object([
              "name": optional(contact.name.map(name)),
              "addresses": .array(contact.addresses.map { .string(MCPTextSanitizer.clean($0)) }),
            ])
          })
      ]),
      resultCount: page.count)
  }
}
