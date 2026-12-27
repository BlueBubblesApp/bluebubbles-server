//  TableVersionsModelTests
//  Each counter moves when its table is written, by whatever path wrote it.
//
//  The contact counter is the one a page reads to stay true while an address book pass
//  finishes under it. The device and audit counters are held by the pages that follow them.

import BBAppStore
import BBAudit
import BBContacts
import BBPersistence
import BBTestCore
import BlueBubblesAppCore
import Foundation
import Testing

@Suite("Table versions")
@MainActor
struct TableVersionsModelTests {

  @Test("The contact counter moves when a contact is written")
  func contactCounterMoves() async throws {
    let database = try AppDatabase.inMemory(
      contributors: [InterfacesSchema.self, AuditSchema.self, ContactsSchema.self])
    let contacts = ContactIndex(database: database)
    let model = TableVersionsModel()
    model.attach(
      devices: DeviceRepository(database: database), audit: AuditRepository(database: database),
      contacts: contacts)
    // The first element of an observation is the table as it is.
    try await waitUntil("the counter to read the table") { model.contacts >= 1 }
    let before = model.contacts

    try await contacts.upsert([ContactRecord(id: "a", source: .macOS, firstName: "Ada")])
    try await waitUntil("the counter to move") { model.contacts > before }
    await model.detach()
  }
}
