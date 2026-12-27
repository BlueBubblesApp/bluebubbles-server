//  ContactInterface
//  Contacts, from the address book and from clients: three interfaces over one index.
//
//  Contacts are the one part of the server's data that is not chat.db: they come from the
//  macOS address book, from Google, and from clients that POST their own. `ContactIndex`
//  holds all three with a precedence order in `app.db`; this family is what the routes, the
//  MCP tools, FindMy and the app talk to.
//
//  **Not in `ServerInterfaces`, and one instance.** That bundle is nil without Full Disk
//  Access, and nothing here reads the message database, so a contact reached through it was
//  refused for a permission it does not need: MCP's `find_contact` answered "no message
//  access", and FindMy took a second, differently configured instance with no ingestor. The
//  composition root builds this once (`ContactInterfaceProviding`) and every caller shares it.
//
//  One type per job, so `private` means something in each, as the message family does:
//
//    - `reader` (`ContactReader`): listings, search, lookups, names, the v1 inline pictures,
//      and the v2 list and picture reads.
//    - `writer` (`ContactWriter`): drafts and batches, deletes, vCard import, uploaded
//      pictures, and which contacts are served.
//    - `refresher` (`ContactRefresher`): re-reading the address book on request.
//
//  The wire projections are `ContactInterface+Serialization`, and the v1 body mappers are
//  `ContactInterface+V1`.

import BBContacts
import BBCore
import Foundation
import Logging

package struct ContactInterface: Sendable {

  package let reader: ContactReader
  package let writer: ContactWriter
  package let refresher: ContactRefresher

  /// Which instance this is. Two built alike are otherwise indistinguishable, and "every
  /// caller shares one" is the property the composition promises, so its tests compare these.
  let identity = Identity()

  final class Identity: Sendable {}

  /// - Parameters:
  ///   - currentIngestor: the address-book reader as published NOW, asked per call. The
  ///     Contacts service publishes it once it starts, after this instance exists, and a
  ///     value captured at construction would refuse every refresh and every address-book
  ///     picture for the life of the process.
  ///   - isEnabled: whether the Contacts integration is switched on, asked EACH time rather
  ///     than captured as a value, for the same reason.
  ///   - askForAccess: prompts for Contacts if macOS has never asked, and does nothing
  ///     otherwise. A closure because the prompt belongs to `PermissionsService`, and a test
  ///     process must not put a real dialog up.
  package init(
    index: ContactIndex,
    currentIngestor: @escaping @Sendable () async -> ContactsIngestor?,
    avatars: ContactAvatarStore = ContactAvatarStore(),
    isEnabled: @escaping @Sendable () async -> Bool = { true },
    askForAccess: @escaping @Sendable () async -> Void = {},
    logger: Logger = Logger(label: "bluebubbles.interface.contact")
  ) {
    let gate = ContactsSwitch(isEnabled: isEnabled)
    self.reader = ContactReader(
      index: index, ingestor: currentIngestor, avatars: avatars, gate: gate, logger: logger)
    self.writer = ContactWriter(index: index, avatars: avatars, gate: gate, logger: logger)
    self.refresher = ContactRefresher(
      ingestor: currentIngestor, gate: gate, askForAccess: askForAccess, logger: logger)
  }

  /// Over a fixed ingestor, or none: a test's, and a caller with no Contacts service.
  package init(
    index: ContactIndex,
    ingestor: ContactsIngestor? = nil,
    avatars: ContactAvatarStore = ContactAvatarStore(),
    isEnabled: @escaping @Sendable () async -> Bool = { true },
    askForAccess: @escaping @Sendable () async -> Void = {},
    logger: Logger = Logger(label: "bluebubbles.interface.contact")
  ) {
    self.init(
      index: index, currentIngestor: { ingestor }, avatars: avatars, isEnabled: isEnabled,
      askForAccess: askForAccess, logger: logger)
  }
}

/// Refuses every serving operation while the Contacts integration is switched off.
///
/// On the INTERFACE rather than in the handlers, per this module's rule that a decision
/// belongs one level below the transport: "off" then means the same thing to the API, to the
/// app, to the MCP tools and to anything added later. The index itself is untouched and still
/// on disk, so switching the integration back on serves it again without re-indexing. One
/// value shared by the three members, so they cannot disagree about it.
struct ContactsSwitch: Sendable {
  let isEnabled: @Sendable () async -> Bool

  func require() async throws {
    guard await isEnabled() else {
      throw InterfaceError.serviceDisabled(
        "The Contacts integration is switched off on this server, so it is not indexing "
          + "your address book and will not serve contacts. Turn it on under All Integrations.",
        service: "app.bluebubbles.core.contacts"
      )
    }
  }
}

/// The refusal for a read that needs the address book while the Contacts service is not
/// running: with the integration switched on, a Contacts permission it was refused, most
/// likely. One sentence for the reader and the refresher, so the two cannot drift.
enum ContactsServiceUnavailable {
  static var error: InterfaceError {
    .unavailable(
      "The address book has not been indexed. The Contacts service did not start; check "
        + "that Contacts access is granted under Settings › Permissions.")
  }
}
