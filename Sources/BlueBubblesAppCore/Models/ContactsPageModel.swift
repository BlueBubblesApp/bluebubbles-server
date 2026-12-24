//  ContactsPageModel
//  What the Contacts page reads, and the six things it changes, off the view.
//
//  The page reads one page of the index at a time (`ContactsQuery`, `ScreenModel`) and can
//  switch contacts on or off one at a time or by account, add a contact or import a vCard
//  file (both stored as a client's upload is), delete the contacts clients uploaded, and
//  re-read the address book. Each change re-reads what it moved: the page, and
//  for a deletion or a re-index the bulk menu's labels and the client count too. That
//  sequencing sat on `ContactsView` as five `private func`s; `ContactsPageModelTests` drives
//  it against a scripted index.
//
//  Every change goes through `screen.perform`, so it runs as the operator and a failure is
//  the screen's action error beside a list that is still valid, never an error page over it.
//
//  `ContactAdministration` is the slice of `ContactInterface` the page uses, as a protocol so
//  a test can answer for the index. The page is the ONLY caller that passes
//  `including: .all`: a switch you cannot see is a switch you cannot undo.

import BBContacts
import BBCore
import BBInterfaces
import Foundation
import Observation

/// What the Contacts page asks of the contact index.
package protocol ContactAdministration: Sendable {
  func search(
    query: String, order: ContactIndex.ContactOrder, direction: SortDirection, limit: Int,
    offset: Int, including inclusion: ContactIndex.ContactInclusion
  ) async throws -> ContactIndex.ContactPage
  func setEnabled(_ enabled: Bool, ids: [String]) async throws
  func setEnabled(_ enabled: Bool, accountLabel: String) async throws -> Int
  func accountLabels() async throws -> [(label: String, count: Int)]
  func clientContactCount() async throws -> Int
  func removeClientContacts() async throws -> Int
  func refresh() async throws -> ContactsIngestResult
  func addContact(_ draft: ContactInterface.ContactDraft) async throws
  func importVCardFile(_ file: Data) async throws -> Int
}

/// The page's slice of the three members, by the names it asks for: the list from the
/// reader, the switches and the deletion from the writer, the re-read from the refresher.
extension ContactInterface: ContactAdministration {
  package func search(
    query: String, order: ContactIndex.ContactOrder, direction: SortDirection, limit: Int,
    offset: Int, including inclusion: ContactIndex.ContactInclusion
  ) async throws -> ContactIndex.ContactPage {
    try await reader.search(
      query: query, order: order, direction: direction, limit: limit, offset: offset,
      including: inclusion)
  }
  package func setEnabled(_ enabled: Bool, ids: [String]) async throws {
    try await writer.setEnabled(enabled, ids: ids)
  }
  package func setEnabled(_ enabled: Bool, accountLabel: String) async throws -> Int {
    try await writer.setEnabled(enabled, accountLabel: accountLabel)
  }
  package func accountLabels() async throws -> [(label: String, count: Int)] {
    try await reader.accountLabels()
  }
  package func clientContactCount() async throws -> Int { try await reader.clientContactCount() }
  package func removeClientContacts() async throws -> Int {
    try await writer.removeClientContacts()
  }
  package func refresh() async throws -> ContactsIngestResult { try await refresher.refresh() }
  package func addContact(_ draft: ContactInterface.ContactDraft) async throws {
    _ = try await writer.create(draft)
  }
  package func importVCardFile(_ file: Data) async throws -> Int {
    try await writer.importVCardFile(file).count
  }
}

@MainActor
@Observable
package final class ContactsPageModel {

  /// The index, or nil while there is no server.
  private let contacts: @MainActor () async -> (any ContactAdministration)?

  /// What to ask the index for. A reference type because the screen's read is a closure
  /// built once, and it has to see the CURRENT query rather than the one that existed when
  /// the page was first shown.
  package let query: ContactsQuery
  package let screen: ScreenModel<ContactIndex.ContactPage>

  /// What the last change did, which is a COUNT rather than a failure: "indexed 412,
  /// skipped 3". Always `.done`: a failure is the screen's action error, beside a list that
  /// is still valid, so the two never compete for the line.
  package private(set) var status: ActionOutcome?
  /// The Account labels the bulk control offers, with their counts.
  package private(set) var accountLabels: [(label: String, count: Int)] = []
  /// How many contacts clients have uploaded, for the delete control's label and its
  /// confirmation.
  package private(set) var clientContactCount = 0

  package init(contacts: @escaping @MainActor () async -> (any ContactAdministration)?) {
    self.contacts = contacts
    let query = ContactsQuery()
    self.query = query
    screen = ScreenModel {
      guard let index = await contacts() else { return nil }
      // Not `(try? …) ?? []`: a contact index that cannot be read must not look like an
      // address book with nobody in it, or the empty state tells the person to grant
      // Contacts access they may already have granted.
      return try await index.search(
        query: query.search.committed, order: query.order,
        direction: query.ascending ? .ascending : .descending,
        limit: query.cursor.limit, offset: query.cursor.offset,
        // The one caller that asks for the switched-off ones; see the header.
        including: .all)
    }
  }

  // MARK: - Reading

  /// What the controls above the table offer: the bulk menu's labels and the client count.
  package func loadSummary() async {
    guard let index = await contacts() else { return }
    // A glance rather than the page's content: a failure here costs the controls their
    // options and nothing else, and the page reports its own read failures already.
    accountLabels = (try? await index.accountLabels()) ?? []
    clientContactCount = (try? await index.clientContactCount()) ?? 0
  }

  // MARK: - Changes

  /// Switches contacts on or off. `screen.perform` re-reads afterwards, so the page shows
  /// what is stored: the write can fail, and a switch that has moved on screen while the
  /// database says otherwise is the worst of the three possible states.
  package func setServed(_ served: Bool, ids: [String]) async {
    let index = await contacts()
    status = nil
    await screen.perform(failureMessage: "Could not change which contacts are served.") {
      try await index.orServerNotRunning().setEnabled(served, ids: ids)
    }
  }

  /// The bulk action, by the label the Account column shows.
  package func setServed(_ served: Bool, accountLabel: String) async {
    let index = await contacts()
    status = nil
    await screen.perform(failureMessage: "Could not change which contacts are served.") {
      let changed = try await index.orServerNotRunning().setEnabled(
        served, accountLabel: accountLabel)
      status = .done(
        "\(changed.counted("contact")) from \(accountLabel) "
          + (served ? "will be served." : "will no longer be served."))
    }
  }

  /// Removes what clients uploaded, and only that: the address book is never a candidate,
  /// because Refresh can re-read it and nothing can re-read a client.
  package func deleteClientContacts() async {
    let index = await contacts()
    status = nil
    await screen.perform(failureMessage: "Could not delete the contacts added by clients.") {
      let removed = try await index.orServerNotRunning().removeClientContacts()
      status = .done("Deleted \(removed.counted("contact")) added by clients.")
    }
    await loadSummary()
  }

  /// Adds one contact, as a client upload is stored. Answers whether it was added, so the
  /// sheet closes on success and stays open, with the screen's error beside it, on a refusal.
  package func addContact(_ draft: ContactInterface.ContactDraft) async -> Bool {
    let index = await contacts()
    status = nil
    await screen.perform {
      try await index.orServerNotRunning().addContact(draft)
      status = .done("Added the contact.")
    }
    await loadSummary()
    return screen.lastActionError == nil
  }

  /// Imports a vCard file's contacts. Always additive: a vCard carries no identity the index
  /// recognizes, so importing a file twice stores its contacts twice, which the result says.
  package func importVCard(_ file: Data) async {
    let index = await contacts()
    status = nil
    await screen.perform {
      let imported = try await index.orServerNotRunning().importVCardFile(file)
      status = .done("Imported \(imported.counted("contact")).")
    }
    await loadSummary()
  }

  /// A file the person chose that could not be read, said where a refused import would be.
  package func reportUnreadable(_ error: any Error) async {
    status = nil
    await screen.perform { throw error }
  }

  /// Re-reads the address book.
  package func refresh() async {
    let index = await contacts()
    status = nil
    // The likely cause, named. "Operation failed" would send someone hunting.
    await screen.perform(
      failureMessage: index == nil
        ? nil : "Could not read the address book, check Contacts permission."
    ) {
      let result = try await index.orServerNotRunning().refresh()
      status = .done("Indexed \(result.indexed), skipped \(result.skipped).")
    }
    // A re-index can add or remove whole accounts, which the bulk menu lists.
    await loadSummary()
  }
}
