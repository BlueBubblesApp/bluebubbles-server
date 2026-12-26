//  ContactRefresher
//  Re-reading the address book on request: `POST contact/refresh`'s job, and the Contacts
//  page's Refresh button.
//
//  The ingestor is asked for per call, because `ContactsService` publishes it after the one
//  `ContactInterface` exists: a value captured at construction would answer "not indexed"
//  for as long as the server runs.

import BBContacts
import BBCore
import Logging

package struct ContactRefresher: Sendable {

  private let ingestor: @Sendable () async -> ContactsIngestor?
  private let gate: ContactsSwitch
  private let askForAccess: @Sendable () async -> Void
  private let logger: Logger

  init(
    ingestor: @escaping @Sendable () async -> ContactsIngestor?, gate: ContactsSwitch,
    askForAccess: @escaping @Sendable () async -> Void, logger: Logger
  ) {
    self.ingestor = ingestor
    self.gate = gate
    self.askForAccess = askForAccess
    self.logger = logger
  }

  /// Re-reads the address book.
  ///
  /// Only `.macOS` contacts are replaced; `.local` ones are the client's own and are not
  /// the address book's to remove.
  ///
  /// **This is a prompt a person can get on any server**, and the one a server with no window
  /// can get again. Somebody has just asked for the address book, by this route or the
  /// Contacts page's button, so a Contacts permission nobody has answered is asked here. If
  /// nobody is at this Mac it gives up within `SystemPermissionProbe.consentPromptDeadline`,
  /// with the refusal `reindexAll` throws. `UnansweredContacts` has the rest of the table.
  package func refresh() async throws -> ContactsIngestResult {
    try await gate.require()
    // Reaching here with the integration switched ON and no ingestor means the service did
    // not start: a Contacts permission it was refused, most likely. The switch above
    // answers the switched-off case, so this can be specific about the one that is left;
    // blaming the permission whatever the cause would send someone with the integration
    // off to System Settings to check a permission they already have.
    guard let ingestor = await ingestor() else { throw ContactsServiceUnavailable.error }
    await askForAccess()
    let result = try await ingestor.reindexAll()
    logger.info(
      "Re-indexed the address book on request",
      metadata: [
        "indexed": .stringConvertible(result.indexed),
        "skipped": .stringConvertible(result.skipped),
        "ms": .stringConvertible(result.duration.milliseconds),
      ])
    return result
  }
}
