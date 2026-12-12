//  ContactIntegrationGateTests
//  Switching the Contacts integration off means contacts are neither used nor served.
//
//  Stopping only the RE-INDEX is not off: every read goes straight to the stored index, so
//  the app would still list contacts and `GET /api/v1/contact` would still answer with them.
//  The gate is on the interface rather than in the handlers so that "off" means the same
//  thing to the API, to the app, and to anything added later.

import BBContacts
import BBInterfaces
import BBPersistence
import BBSerialization
import Foundation
import GRDB
import Testing

@Suite("Contacts integration gate")
struct ContactIntegrationGateTests {

  private func makeIndex() throws -> ContactIndex {
    let database = try AppDatabase.inMemory(contributors: [ContactsSchema.self])
    return ContactIndex(database: database)
  }

  private func interface(enabled: Bool) throws -> ContactInterface {
    ContactInterface(index: try makeIndex(), isEnabled: { enabled })
  }

  @Test("A vCard file is refused for its contents before the switch is asked")
  func vCardFileRefusalsComeFirst() async throws {
    // The route's order: bytes that are not UTF-8, then a file with no usable card, then the
    // switch. An unreadable upload on a server with Contacts off is told what is wrong with
    // the file.
    let contacts = try interface(enabled: false)
    await #expect(throws: InterfaceError.invalidRequest("the vCard file is not valid UTF-8")) {
      _ = try await contacts.writer.importVCardFile(Data([0xFF, 0xFE, 0xFD]))
    }
    await #expect(throws: InterfaceError.invalidRequest("no usable contacts in that file")) {
      _ = try await contacts.writer.importVCardFile(Data("BB test, not a vCard".utf8))
    }
    let card = Data(
      """
      BEGIN:VCARD
      VERSION:3.0
      N:Example;Ada;;;
      FN:Ada Example
      EMAIL;TYPE=INTERNET:someone@example.com
      END:VCARD
      """.utf8)
    let gated = await #expect(throws: InterfaceError.self) {
      _ = try await contacts.writer.importVCardFile(card)
    }
    guard case .serviceDisabled? = gated else {
      Issue.record(
        "a usable file on a server with Contacts off was refused with \(String(describing: gated))")
      return
    }
    #expect(try await self.interface(enabled: true).writer.importVCardFile(card).count == 1)
  }

  @Test("Reading refuses while the integration is off")
  func readingRefuses() async throws {
    let contacts = try interface(enabled: false)

    await #expect(throws: InterfaceError.self) { try await contacts.reader.list() }
    await #expect(throws: InterfaceError.self) { try await contacts.reader.count() }
    await #expect(throws: InterfaceError.self) {
      try await contacts.reader.find(addresses: ["a@b.c"])
    }
    await #expect(throws: InterfaceError.self) { try await contacts.reader.contact(id: "x") }
    await #expect(throws: InterfaceError.self) {
      try await contacts.reader.contact(externalID: "x")
    }
    await #expect(throws: InterfaceError.self) {
      try await contacts.reader.displayNames(for: ["a@b.c"])
    }
  }

  @Test("Writing refuses too")
  func writingRefuses() async throws {
    // A contact POSTed into an index nothing serves is a write with no reader.
    let contacts = try interface(enabled: false)
    await #expect(throws: InterfaceError.self) {
      try await contacts.writer.create(.init(firstName: "Ada"))
    }
    await #expect(throws: InterfaceError.self) { try await contacts.writer.delete(id: "x") }
    await #expect(throws: InterfaceError.self) { try await contacts.refresher.refresh() }
    let cards = VCard.parse(
      """
      BEGIN:VCARD
      VERSION:3.0
      N:Example;Ada;;;
      FN:Ada Example
      EMAIL;TYPE=INTERNET:someone@example.com
      END:VCARD
      """)
    #expect(!cards.isEmpty)
    await #expect(throws: InterfaceError.self) { try await contacts.writer.importVCards(cards) }
  }

  @Test("The refusal names the integration and the switch")
  func refusalIsActionable() async throws {
    let contacts = try interface(enabled: false)
    do {
      _ = try await contacts.reader.list()
      Issue.record("expected a refusal")
    } catch let error as InterfaceError {
      guard case .serviceDisabled(_, let service) = error else {
        Issue.record("expected .serviceDisabled, got \(error)")
        return
      }
      #expect(service == "app.bluebubbles.core.contacts")
      // The sentence has to say what to do, because it is what a client shows a person.
      #expect(error.body.contains("Integrations"))
    }
  }

  @Test("Switched on, the same reads work: the index was never touched")
  func enabledStillReads() async throws {
    // The point of gating rather than clearing: turning it back on serves what was already
    // indexed, with no re-index needed.
    let contacts = try interface(enabled: true)
    #expect(try await contacts.reader.count() == 0)
    #expect(try await contacts.reader.list().isEmpty)
  }

  @Test("The gate is asked per call, not captured once")
  func gateIsLive() async throws {
    // `AppContext` caches the interfaces it builds, so a flag read at construction would
    // answer with whatever the setting said when the server started.
    let enabled = LiveFlag()
    let contacts = ContactInterface(index: try makeIndex(), isEnabled: { await enabled.value })

    #expect(try await contacts.reader.count() == 0)
    await enabled.set(false)
    await #expect(throws: InterfaceError.self) { try await contacts.reader.count() }
    await enabled.set(true)
    #expect(try await contacts.reader.count() == 0)
  }
}

/// A setting somebody flips while the server is running.
private actor LiveFlag {
  private(set) var value = true
  func set(_ newValue: Bool) { value = newValue }
}
