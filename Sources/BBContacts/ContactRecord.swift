//  ContactRecord
//  The contact model: `ContactSource`, `ContactAccount`, `AddressKind` and `ContactRecord`.
//
//  Its own file so a caller handed a record opens its shape and not the indexed lookup that
//  produced it (`ContactIndex.swift`). Nothing here touches the database; a record is what
//  the index stores and answers with.

import BBCore
import CryptoKit
import Foundation

package enum ContactSource: Int, Sendable, Codable, CaseIterable {
  /// Highest precedence: it is the address book the user actually curates.
  ///
  /// This covers EVERY account configured in Contacts: iCloud, on-device, and CardDAV
  /// accounts including Google. There is deliberately no separate Google case: the current
  /// server has one only because `node-mac-contacts` cannot see CardDAV contacts, and that
  /// is a bug in how it enumerates rather than something the address book withholds.
  case macOS = 0
  /// Contacts created through POST /api/v1/contact. Lowest precedence.
  ///
  /// Raw value 2, with 1 left unused where the Google source was: the numbers are stored
  /// in the database, so renumbering would silently reinterpret existing rows.
  case local = 2

  /// What a person calls it: the Account column's fallback, and the label the bulk control
  /// groups under. Here rather than in the app because the SQL that groups by it needs the
  /// same string, and two spellings would put a group in the menu that no row displays.
  package var label: String {
    switch self {
    case .macOS: "Address Book"
    case .local: "Local"
    }
  }
}

/// Which account in Contacts a record synced from.
///
/// `ContactSource` answers "did this come from the address book or from our own API", which is
/// a different question and is frozen into the wire format as `db`/`api`. This answers "which
/// account in the address book", which is what a user actually wants to know when two entries
/// for the same person disagree.
///
/// The name is kept verbatim alongside the inferred kind ON PURPOSE. Contacts.framework exposes
/// a container's type (`local`, `cardDAV`, `exchange`) but not the service behind it: iCloud
/// and Google are both CardDAV, so the kind is a heuristic over the container name. Keeping the
/// name means a wrong guess is visible rather than authoritative.
package struct ContactAccount: Sendable, Codable, Equatable {

  package enum Kind: String, Sendable, Codable, CaseIterable {
    case onThisMac
    case iCloud
    case google
    case exchange
    case other
    /// Not from the address book at all: created through POST /api/v1/contact.
    case server
  }

  package var kind: Kind
  /// The container's name as Contacts reports it, when there is one.
  package var name: String?

  package init(kind: Kind, name: String? = nil) {
    self.kind = kind
    self.name = name
  }

  /// What to show a user.
  package var label: String {
    switch kind {
    case .onThisMac: "On this Mac"
    case .iCloud: "iCloud"
    case .google: "Google"
    case .exchange: "Exchange"
    // The container's own name is more use than the word "other".
    case .other: name.flatMap { $0.isEmpty ? nil : $0 } ?? "Other account"
    case .server: "Local"
    }
  }

  /// Infers the account from a container's type and name.
  ///
  /// `containerType` is the raw `CNContainerType` value, passed as a string so this stays
  /// testable without Contacts.framework and without a platform gate.
  package static func infer(containerType: String, name: String?) -> ContactAccount {
    let trimmed = (name ?? "").trimmingCharacters(in: .whitespaces)
    let lowered = trimmed.lowercased()

    switch containerType {
    case "local":
      return ContactAccount(kind: .onThisMac, name: trimmed.isEmpty ? nil : trimmed)
    case "exchange":
      return ContactAccount(kind: .exchange, name: trimmed.isEmpty ? nil : trimmed)
    case "cardDAV":
      // Both iCloud and Google arrive as CardDAV, so the name is the only signal.
      if lowered.contains("google") || lowered.contains("gmail") {
        return ContactAccount(kind: .google, name: trimmed)
      }
      // "Card" is what iCloud's container has been called since the AddressBook days;
      // an empty name is the other way it shows up.
      if lowered.contains("icloud") || lowered == "card" || trimmed.isEmpty {
        return ContactAccount(kind: .iCloud, name: trimmed.isEmpty ? nil : trimmed)
      }
      return ContactAccount(kind: .other, name: trimmed)
    default:
      return ContactAccount(kind: .other, name: trimmed.isEmpty ? nil : trimmed)
    }
  }
}

package enum AddressKind: Int, Sendable, Codable {
  case phone = 0
  case email = 1
}

package struct ContactRecord: Sendable, Identifiable, Codable {
  package let id: String
  package let source: ContactSource
  package var firstName: String?
  package var lastName: String?
  package var displayName: String?
  package var nickname: String?
  package var birthday: String?
  /// The identifier in the source system. Identity keys off THIS rather than off the name,
  /// so two people with the same name do not collide.
  package var externalID: String?
  /// The id as clients see it: the stored key with the address-book prefix removed.
  ///
  /// A computed projection rather than a second stored column, because there is only one
  /// identifier: the prefix is a namespacing detail of sharing one table between two
  /// sources, and nothing outside storage should know about it.
  package var wireID: String {
    id.hasPrefix(ContactIndex.addressBookPrefix)
      ? String(id.dropFirst(ContactIndex.addressBookPrefix.count)) : id
  }
  package var phoneNumbers: [String]
  package var emailAddresses: [String]
  /// Which address-book account this came from, when it came from one.
  package var account: ContactAccount?
  /// Whether a picture exists for this contact, without the picture.
  ///
  /// For an address-book contact it is Contacts' own image-available flag, read during the
  /// index pass at no image cost. For a contact a client created it is whether that client
  /// uploaded one, which `avatarHash` says, so the two never disagree for that source.
  package var hasAvatar: Bool
  /// The SHA-256 of the picture a client uploaded for this contact, in lowercase hex, and the
  /// name of its file in `ContactAvatarStore`. Always nil for an address-book contact: its
  /// picture lives in Contacts and is read from there on demand.
  package var avatarHash: String?
  /// When the stored fields last changed. Set by the index on a read; ignored on a write,
  /// where the index decides it.
  package var updatedAt: Date?

  package init(
    id: String,
    source: ContactSource,
    firstName: String? = nil,
    lastName: String? = nil,
    displayName: String? = nil,
    nickname: String? = nil,
    birthday: String? = nil,
    externalID: String? = nil,
    phoneNumbers: [String] = [],
    emailAddresses: [String] = [],
    account: ContactAccount? = nil,
    hasAvatar: Bool = false,
    avatarHash: String? = nil,
    updatedAt: Date? = nil
  ) {
    self.id = id
    self.source = source
    self.firstName = firstName
    self.lastName = lastName
    self.displayName = displayName
    self.nickname = nickname
    self.birthday = birthday
    self.externalID = externalID
    self.phoneNumbers = phoneNumbers
    self.emailAddresses = emailAddresses
    self.account = account
    self.hasAvatar = hasAvatar || avatarHash != nil
    self.avatarHash = avatarHash
    self.updatedAt = updatedAt
  }

  /// A digest of everything this contact serializes, the same in every process.
  ///
  /// It is what makes `updated_at` a change marker: a write whose digest matches the stored
  /// one changed nothing and leaves the timestamp alone. SHA-256 rather than `Hasher`,
  /// which Swift seeds per process: a seeded digest would differ after every restart and mark
  /// the whole address book as changed each time.
  ///
  /// Each field is length-prefixed so two different contacts cannot spell the same input,
  /// and addresses are sorted so the order Contacts happens to return them in is not a
  /// change. `updatedAt` is not an input, since it is the output.
  package var contentHash: String {
    var hasher = SHA256()
    func feed(_ value: String?) {
      let bytes = Array((value ?? "").utf8)
      // The marker separates nil from empty, which serialize differently.
      hasher.update(data: [value == nil ? 0 : 1])
      withUnsafeBytes(of: UInt32(bytes.count).littleEndian) { hasher.update(bufferPointer: $0) }
      hasher.update(data: bytes)
    }
    feed(id)
    feed(String(source.rawValue))
    feed(firstName)
    feed(lastName)
    feed(displayName)
    feed(nickname)
    feed(birthday)
    feed(externalID)
    feed(String(phoneNumbers.count))
    phoneNumbers.sorted().forEach(feed)
    feed(String(emailAddresses.count))
    emailAddresses.sorted().forEach(feed)
    feed(account?.kind.rawValue)
    feed(account?.name)
    feed(hasAvatar ? "1" : "0")
    feed(avatarHash)
    return hasher.finalize().hexString()
  }
}
