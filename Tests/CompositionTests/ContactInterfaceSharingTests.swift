//  ContactInterfaceSharingTests
//  The server builds one contact interface, and everything that names a contact holds it.
//
//  The contact interface used to live in the message bundle, which is nil without Full Disk
//  Access, so FindMy built a second one beside it with no ingestor, and MCP's `find_contact`
//  refused on a server with no chat.db. These hold the composition to one instance (by its
//  identity, since two built alike are otherwise indistinguishable) and to answering without
//  message access.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBContacts
import BBCore
import BBTestSupport
import Foundation
import Testing

@testable import BBInterfaces
@testable import BlueBubblesServerCore

@Suite("One contact interface")
struct ContactInterfaceSharingTests {

  @Test("The container, MCP and FindMy hold the same contact interface")
  func oneInstance() async throws {
    let context = try await AppContextFixture.make()
    let one = context.contactInterface.identity

    let sameContainer = context.contactInterface.identity === one
    #expect(sameContainer, "the container built it more than once")
    let sameMCP = MCPServiceHost(context).contacts.identity === one
    #expect(sameMCP, "MCP holds a second one")
    let findMy = await context.findMyInterface()
    let sameFindMy = findMy.contacts?.identity === one
    #expect(sameFindMy, "FindMy holds a second one")
  }

  @Test("FindMy names a friend from the contact the server's interface stored")
  func findMyNamesThroughTheSharedInstance() async throws {
    let context = try await AppContextFixture.make()
    _ = try await context.contactInterface.writer.create(
      ContactInterface.ContactDraft(
        firstName: "Ada", lastName: "Example", phoneNumbers: ["+12025550143"]))

    let findMy = await context.findMyInterface()
    #expect(await findMy.contactName(for: "+12025550143") == "Ada Example")
  }

  @Test("Contacts are served on a server with no message access")
  func noFullDiskAccessNeeded() async throws {
    let context = try await AppContextFixture.make()
    #expect(await context.interfaces() == nil, "the fixture was meant to have no chat.db")

    let created = try await context.contactInterface.writer.create(
      ContactInterface.ContactDraft(firstName: "Ada", phoneNumbers: ["+12025550143"]))
    let names = try await context.contactInterface.reader.displayNames(for: ["+12025550143"])
    #expect(names["+12025550143"] == "Ada")
    #expect(try await context.contactInterface.reader.contact(id: created.id)?.id == created.id)
  }
}
