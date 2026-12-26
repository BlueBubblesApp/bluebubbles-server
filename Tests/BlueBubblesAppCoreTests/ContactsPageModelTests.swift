//  ContactsPageModelTests
//  The Contacts page's reads and changes, against a scripted index.
//
//  What is asserted is the sequence each button runs: the page asks for the switched-off
//  contacts too, a change re-reads the page, a deletion and a re-index re-read the bulk
//  menu's labels and the client count, and a failure is the screen's action error beside a
//  page that is still there rather than an error page over it.

import BBContacts
import BBCore
import BBInterfaces
import BlueBubblesAppCore
import Foundation
import Testing
import os

@Suite("Contacts page model")
@MainActor
struct ContactsPageModelTests {

  /// An index that answers from fixed values and records what it was asked.
  final class ScriptedIndex: ContactAdministration, Sendable {
    struct State {
      var searches: [(query: String, includeDisabled: Bool)] = []
      var enabled: [(Bool, [String])] = []
      var clientContacts = 3
      var refreshFails = false
      var added: [ContactInterface.ContactDraft] = []
      var imported: [Data] = []
    }
    let state = OSAllocatedUnfairLock(initialState: State())

    func search(
      query: String, order: ContactIndex.ContactOrder, direction: SortDirection, limit: Int,
      offset: Int, including inclusion: ContactIndex.ContactInclusion
    ) async throws -> ContactIndex.ContactPage {
      state.withLock { $0.searches.append((query, inclusion == .all)) }
      return ContactIndex.ContactPage(contacts: [], total: 0)
    }
    func setEnabled(_ enabled: Bool, ids: [String]) async throws {
      state.withLock { $0.enabled.append((enabled, ids)) }
    }
    func setEnabled(_ enabled: Bool, accountLabel: String) async throws -> Int { 12 }
    func accountLabels() async throws -> [(label: String, count: Int)] {
      [("iCloud", 10), ("Client", state.withLock { $0.clientContacts })]
    }
    func clientContactCount() async throws -> Int { state.withLock { $0.clientContacts } }
    func removeClientContacts() async throws -> Int {
      state.withLock { state in
        let removed = state.clientContacts
        state.clientContacts = 0
        return removed
      }
    }
    func addContact(_ draft: ContactInterface.ContactDraft) async throws {
      if draft.firstName == "refuse" { throw CancellationErrorStandIn() }
      state.withLock {
        $0.added.append(draft)
        $0.clientContacts += 1
      }
    }
    func importVCardFile(_ file: Data) async throws -> Int {
      state.withLock {
        $0.imported.append(file)
        $0.clientContacts += 2
      }
      return 2
    }
    func refresh() async throws -> ContactsIngestResult {
      if state.withLock({ $0.refreshFails }) { throw CancellationErrorStandIn() }
      return ContactsIngestResult(indexed: 412, skipped: 3, duration: .seconds(1))
    }
  }

  private struct CancellationErrorStandIn: Error {}

  @Test("The page asks for the switched-off contacts too")
  func readIncludesDisabled() async {
    let index = ScriptedIndex()
    let page = ContactsPageModel(contacts: { index })
    await page.screen.reload()
    #expect(index.state.withLock { $0.searches.map(\.includeDisabled) } == [true])
  }

  @Test("Switching one contact writes it, then re-reads the page")
  func setServedRereads() async {
    let index = ScriptedIndex()
    let page = ContactsPageModel(contacts: { index })
    await page.screen.reload()

    await page.setServed(false, ids: ["contact-1"])

    #expect(index.state.withLock { $0.enabled.map(\.1) } == [["contact-1"]])
    #expect(index.state.withLock { $0.searches.count } == 2)
    #expect(page.screen.problem == nil)
  }

  @Test("A bulk change says how many it moved")
  func bulkStatus() async {
    let page = ContactsPageModel(contacts: { ScriptedIndex() })
    await page.setServed(false, accountLabel: "iCloud")
    #expect(page.status == .done("12 contacts from iCloud will no longer be served."))
  }

  @Test("Deleting client contacts says how many, and re-reads the count it changed")
  func deleteClientContacts() async {
    let index = ScriptedIndex()
    let page = ContactsPageModel(contacts: { index })
    await page.loadSummary()
    #expect(page.clientContactCount == 3)

    await page.deleteClientContacts()
    #expect(page.status == .done("Deleted 3 contacts added by clients."))
    #expect(page.clientContactCount == 0)
  }

  @Test("A re-index says what it indexed; one that fails names the likely cause")
  func refresh() async {
    let index = ScriptedIndex()
    let page = ContactsPageModel(contacts: { index })
    await page.refresh()
    #expect(page.status == .done("Indexed 412, skipped 3."))

    index.state.withLock { $0.refreshFails = true }
    await page.refresh()
    #expect(page.status == nil)
    #expect(page.screen.problem?.contains("Contacts permission") == true)
  }

  @Test("Adding a contact stores the draft, says so, and moves the client count")
  func addContact() async throws {
    let index = ScriptedIndex()
    let page = ContactsPageModel(contacts: { index })
    var form = NewContactForm()
    form.firstName = "Ada"
    form.phoneNumbers = "+12025550143"
    let draft = try #require(form.draft)

    #expect(await page.addContact(draft))
    #expect(index.state.withLock { $0.added } == [draft])
    #expect(page.status == .done("Added the contact."))
    #expect(page.clientContactCount == 4)
  }

  @Test("A refused contact answers false, so the sheet stays open with the error")
  func addContactRefused() async {
    let index = ScriptedIndex()
    let page = ContactsPageModel(contacts: { index })
    let added = await page.addContact(
      ContactInterface.ContactDraft(firstName: "refuse", phoneNumbers: ["+12025550143"]))
    #expect(!added)
    #expect(page.status == nil)
    #expect(page.screen.problem != nil)
  }

  @Test("Importing a vCard file says how many it imported")
  func importVCard() async {
    let index = ScriptedIndex()
    let page = ContactsPageModel(contacts: { index })
    let file = Data("BEGIN:VCARD".utf8)
    await page.importVCard(file)
    #expect(index.state.withLock { $0.imported } == [file])
    #expect(page.status == .done("Imported 2 contacts."))
    #expect(page.clientContactCount == 5)
  }

  @Test("With no server a change says so, rather than doing nothing")
  func noServer() async {
    let page = ContactsPageModel(contacts: { nil })
    await page.refresh()
    #expect(page.screen.problem == ServerNotRunning().body)
  }
}
