//  ContactInterface+V1
//  What the v1 contact routes read from a body or a query: a contact as a client describes
//  one, the addresses a query names, which pictures a read asks for, and a picture sent as
//  base64 text.

import BBContacts
import BBCore
import Foundation

extension ContactInterface {

  // MARK: - A contact as a caller describes one

  /// A contact as a caller describes one: what this server stores for a contact it did not
  /// read from the address book.
  package struct ContactDraft: Sendable, Equatable {
    package var firstName: String?
    package var lastName: String?
    package var displayName: String?
    package var nickname: String?
    package var birthday: String?
    package var externalID: String?
    package var phoneNumbers: [String]
    package var emailAddresses: [String]
    /// What the write does to the contact's uploaded picture.
    package var avatar: AvatarUpload

    /// What a write says about a contact's picture.
    ///
    /// Four cases because "no picture in the request" and "remove the picture" are different
    /// requests that an optional would spell the same way: a client re-sending its address
    /// book sends most contacts with no `avatar` at all, and reading that as a removal
    /// deletes every picture on the next sync.
    package enum AvatarUpload: Sendable, Equatable {
      /// The write does not mention a picture; the stored one stays.
      case keep
      /// The stored picture is removed.
      case clear
      /// The picture's bytes, from a caller that holds them.
      case picture(Data)
      /// The picture as base64 text, decoded when the contact is written.
      ///
      /// Kept encoded until then because a batch is turned into drafts before any of it is
      /// written: decoding up front holds every picture in a sync twice, as text in the
      /// parsed body and as bytes here, where decoding at the write holds one.
      case encoded(String)
    }

    package init(
      firstName: String? = nil, lastName: String? = nil, displayName: String? = nil,
      nickname: String? = nil, birthday: String? = nil, externalID: String? = nil,
      phoneNumbers: [String] = [], emailAddresses: [String] = [],
      avatar: AvatarUpload = .keep
    ) {
      self.firstName = firstName
      self.lastName = lastName
      self.displayName = displayName
      self.nickname = nickname
      self.birthday = birthday
      self.externalID = externalID
      self.phoneNumbers = phoneNumbers
      self.emailAddresses = emailAddresses
      self.avatar = avatar
    }

    /// One v1 entry, read leniently: a field of the wrong type reads as absent, and nothing
    /// is refused here. `ContactWriter` decides what is acceptable, for every caller.
    ///
    /// Accepts both the bare-string and the `{ address: ... }` spelling for phone numbers and
    /// emails, because clients send both: the response shape uses objects, and some clients
    /// echo that back on create.
    ///
    /// `avatar` is the picture as base64 text, which is how the reference takes it on a
    /// create and on an update. Absent or null leaves the stored picture alone, on both. A
    /// string replaces it, and a string with no picture in it (empty, or nothing that
    /// decodes) removes it, because the reference stores what it is sent and then reads
    /// nothing back out of it.
    package init(v1 body: JSONValue) {
      self.init(
        v1: body["firstName"]?.stringValue, lastName: body["lastName"]?.stringValue,
        displayName: body["displayName"]?.stringValue, nickname: body["nickname"]?.stringValue,
        birthday: body["birthday"]?.stringValue,
        externalID: body["externalId"]?.stringValue ?? body["externalID"]?.stringValue,
        phoneNumbers: body["phoneNumbers"]?.arrayValue, emails: body["emails"]?.arrayValue,
        emailAddresses: body["emailAddresses"]?.arrayValue, avatar: body["avatar"]?.stringValue)
    }

    /// One v1 entry from its fields as a route read them, through its declarations: the
    /// address lists as their raw elements. A number in one is kept as its digits, as the
    /// reference stores each element as it arrives (`addAddressToContact`).
    package init(
      v1 firstName: String?, lastName: String?, displayName: String?, nickname: String?,
      birthday: String?, externalID: String?, phoneNumbers: [JSONValue]?,
      emails: [JSONValue]?, emailAddresses: [JSONValue]?, avatar: String?
    ) {
      func addresses(_ elements: [JSONValue]?) -> [String] {
        (elements ?? []).compactMap { entry in
          entry.stringValue ?? entry["address"]?.stringValue ?? entry.intValue.map(String.init)
        }
      }
      self.init(
        firstName: firstName, lastName: lastName, displayName: displayName, nickname: nickname,
        birthday: birthday, externalID: externalID, phoneNumbers: addresses(phoneNumbers),
        emailAddresses: addresses(emails) + addresses(emailAddresses),
        avatar: avatar.map(AvatarUpload.encoded) ?? .keep)
    }
  }

  /// The bytes base64 text stands for, read the way the reference's decoder reads it: the
  /// URL-safe alphabet as well as the standard one, padding optional, and anything that is
  /// not a base64 digit skipped rather than refused.
  ///
  /// As lenient as that because the text was accepted as it stood: a client that wraps its
  /// lines, or leaves the padding off, has had its picture stored and returned, and a strict
  /// decoder would start dropping it.
  static func decodeBase64(_ text: String) -> Data {
    var digits: [UInt8] = []
    digits.reserveCapacity(text.utf8.count + 3)
    for byte in text.utf8 {
      switch byte {
      case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
        UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "/"):
        digits.append(byte)
      case UInt8(ascii: "-"): digits.append(UInt8(ascii: "+"))
      case UInt8(ascii: "_"): digits.append(UInt8(ascii: "/"))
      default: continue
      }
    }
    // One digit over a multiple of four carries six bits, which is no byte.
    if digits.count % 4 == 1 { digits.removeLast() }
    while digits.count % 4 != 0 { digits.append(UInt8(ascii: "=")) }
    return Data(base64Encoded: Data(digits)) ?? Data()
  }

  // MARK: - What a read asks for

  /// The `addresses` of `POST /api/v1/contact/query`: a list of strings, or nothing.
  ///
  /// Refused rather than coerced. Absent is "list every contact", which is a documented
  /// shape of this route; a STRING where a list belongs is a client bug, and turning it into
  /// "list every contact" answers a question nobody asked with a page of everyone. The
  /// reference refuses it in its handler with this sentence, which is why the rule table has
  /// no entry for the field.
  package static func addresses(v1 raw: JSONValue?) throws -> [String] {
    guard let raw, !raw.isNull else { return [] }
    guard let elements = raw.arrayValue else {
      throw InterfaceError.invalidRequest("Addresses must be an array of strings!")
    }
    return try elements.map { element in
      guard let address = element.stringValue else {
        throw InterfaceError.invalidRequest("Addresses must be an array of strings!")
      }
      return address
    }
  }

  /// Which contacts a read wants pictures for.
  ///
  /// Two answers because the reference gives two. Besides `avatar` it recognizes the
  /// address book's own property names, and not the same ones for both kinds of contact:
  /// `contactImage` and `contactThumbnailImage` bring back an uploaded picture and an
  /// address-book one, while `contactImageThumbnail` is read for an address-book contact
  /// alone.
  struct AvatarRequest: Equatable, Sendable {
    /// Pictures clients uploaded for the contacts they created.
    var uploaded: Bool
    /// Pictures read from Contacts.
    var addressBook: Bool
  }

  /// `extraProperties` as a picture request: matched per comma-separated element,
  /// case-insensitively, the way every other relation list on this API is read.
  static func avatarRequest(_ raw: String?) -> AvatarRequest {
    var request = AvatarRequest(uploaded: false, addressBook: false)
    guard let raw else { return request }
    for element in raw.lowercased().split(separator: ",") {
      let name = element.trimmingCharacters(in: .whitespaces)
      if name.contains("avatar") || name == "contactimage" || name == "contactthumbnailimage" {
        request.uploaded = true
        request.addressBook = true
      } else if name == "contactimagethumbnail" {
        request.addressBook = true
      }
    }
    return request
  }
}
