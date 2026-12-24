//  AdditiveRoutes+Contacts
//  The v2 contact list, contact pictures and the contact card.
//
//  Part of `AdditiveRoutes`, whose header says what an additive route is. The order of
//  the routes inside each group is the order they register in, and is load-bearing;
//  the order the groups mount in is `AdditiveRoutes.all`, not the order of these files.

import BBAuth
import BBLicenseModel
import BBRouteContract
import Foundation

extension AdditiveRoutes {

  /// The contact list a client keeps a copy of: no images, and a revision to compare.
  /// Served without Full Disk Access, as the picture routes are: contacts are not in chat.db.
  ///
  /// v1's list carries every picture inline as base64 and cannot say "nothing changed", so a
  /// client pays for the whole address book on every connect. This one answers a current
  /// copy with a 304, and a changed one with entries that say which pictures to fetch.
  ///
  /// The same path as v1's list under the other version, on purpose, as `alerts` is: the
  /// same resource in the shape v1 cannot change to. A group of its own, so `contactAvatar`
  /// stays among the groups held to sharing no path with v1.
  package static let contactList = RouteGroup(
    "Contact List", prefix: "contact", apiVersion: RouteTable.latestVersion,
    routes: [
      .init(
        .get, "", .contactListV2, input: ContactListV2Input.input, response: .contactListV2)
    ])

  /// A contact's picture as a resource of its own: read with an entity tag, so a current
  /// copy costs a 304, and replaced or removed for a contact a client created. v1's inline
  /// `avatar` field stays exactly as it is.
  package static let contactAvatar = RouteGroup(
    "Contact Avatar", prefix: "contact", apiVersion: RouteTable.latestVersion,
    routes: [
      .init(.get, ":id/avatar", .contactAvatar, response: .contactAvatar),
      .init(
        .put, ":id/avatar", .contactAvatarUpload, scope: .serverAdmin,
        maximumBodyBytes: contactAvatarBodyLimit, input: ContactAvatarUploadInput.input,
        response: .contactAvatarUpload),
      .init(
        .delete, ":id/avatar", .contactAvatarDelete, scope: .serverAdmin,
        input: ContactAvatarDeleteInput.input, response: .contactAvatarDelete),
    ])

  /// The largest picture the upload route reads: one mebibyte, the picture store's own cap,
  /// so a larger body is refused as it arrives rather than buffered to the server-wide
  /// ceiling first. Written out because this module does not know the store; a test holds
  /// the two equal.
  package static let contactAvatarBodyLimit = 1_048_576

  /// The shared contact card, with everything the helper actually reports.
  ///
  /// v1's `icloud/contact` is frozen at the reference's two keys (`name` and `avatar`)
  /// and `Fixtures/http/get_api_v1_icloud_contact-5baa61-200.json` is what holds it there.
  /// `NicknameInfo` carries more than that: which handle the card belongs to, and whether a
  /// card was shared at all, which a client cannot otherwise distinguish from a person who
  /// shared one containing nothing.
  ///
  /// Additive rather than a change to v1, for the standing reason: an extra key in a v1
  /// response fails the parity diff exactly like a missing one.
  package static let contactCard = RouteGroup(
    "Contact Card", prefix: "icloud", apiVersion: RouteTable.latestVersion,
    routes: [
      .init(
        .get, "contact", .icloudContactCardV2, requires: .privateAPI,
        input: IcloudContactCardV2Input.input,
        response: .icloudContactCardV2, message: "Successfully fetched contact card!")
    ])
}
