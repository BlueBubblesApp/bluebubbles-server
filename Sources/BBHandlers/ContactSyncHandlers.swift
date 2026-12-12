//  ContactSyncHandlers
//  The v2 contact routes: the list a client keeps a copy of, and a contact's picture read,
//  replaced and removed on its own.
//
//  Both reads answer `If-None-Match` with a 304 (`CacheValidation`), and both say
//  `private, no-cache`: the copy is kept, and asked about before each use. The list is
//  compared by a revision of everything served, read without the list. A picture a client
//  uploaded is compared by the digest on its contact's row, so a current copy is answered
//  with no file read; the address book's has no stored digest, so its tag is a digest of
//  the thumbnail and costs the one image read.
//
//  Everything goes through the server's one `ContactInterface`, as the v1 contact routes do:
//  that is where a switched-off Contacts integration is refused. Neither group declares
//  `.chatDatabase`: a contact lives in `app.db` and the address book, so these answer on a
//  server without Full Disk Access. The v1 group keeps its requirement; see
//  `RouteTable.contact`.

import BBCore
import BBHTTPAPI
import BBInterfaces
import BBRouteContract
import BBSerialization
import Foundation

package enum ContactSyncHandlers {

  package static func register(
    into registry: inout HandlerRegistry, context: some ContactInterfaceProviding
  ) {
    registry.register(.contactListV2, contacts: context) { request, contacts in
      try await contactListV2(request, contacts: contacts.reader)
    }
    registry.register(.contactAvatar, contacts: context) { request, contacts in
      try await contactAvatar(request, contacts: contacts.reader)
    }
    registry.register(.contactAvatarUpload, contacts: context) { request, contacts in
      try await contactAvatarUpload(request, contacts: contacts.writer)
    }
    registry.register(.contactAvatarDelete, contacts: context) { request, contacts in
      let contact = try await contacts.writer.removeAvatar(
        id: try request.requirePathParameter("id"))
      return .encoded(ContactInterface.serialize(avatarOf: contact))
    }
  }

  /// The served contacts, paged, with no images.
  ///
  /// `metadata.revision` changes whenever anything listed does, and the `ETag` carries it
  /// with the window, so a client that sends its tag back is answered 304 before the page
  /// is read. `metadata.total` and the revision ride on every page: a client walking the
  /// list knows when it has all of it, and a revision that changes between two pages says
  /// the walk has to start again.
  ///
  /// `extraProperties` is refused rather than ignored. On v1 it asks for inline pictures,
  /// which this list never carries, and a client that sent it and was answered 200 would
  /// wait for pictures that are not coming.
  static func contactListV2(
    _ request: APIRequestContext, contacts: ContactReader
  ) async throws -> RouteResult {
    guard try request.read(ContactListV2Input.extraProperties) == nil else {
      throw BadRequest(
        "`extraProperties` is not accepted here: this list carries no inline pictures. Read "
          + "`hasAvatar` and `avatarHash` on each contact and fetch a picture from "
          + "`GET /api/v2/contact/:id/avatar`.")
    }
    let page = Page(
      limit: try request.read(ContactListV2Input.limit),
      offset: try request.read(ContactListV2Input.offset), defaultLimit: 1000)
    let current = listValidation(revision: try await contacts.listRevision(), page)
    if current.isSatisfied(byIfNoneMatch: request.header("If-None-Match")) {
      return .notModified(current)
    }
    // Tagged with the revision the page was read under, which is the listing's own: an
    // index pass may have committed since the revision above was read.
    let listing = try await contacts.listing(limit: page.limit, offset: page.offset)
    return .cached(
      .page(
        listing.contacts.map { ContactInterface.serialize(listed: $0) }, page, total: listing.total,
        extra: ["revision": .string(listing.revision)]),
      listValidation(revision: listing.revision, page))
  }

  /// A page's tag: the list's revision and the window, since another page of the same list
  /// is another answer.
  private static func listValidation(revision: String, _ page: Page) -> CacheValidation {
    .revalidated("\(revision)-\(page.offset)-\(page.limit)")
  }

  /// One contact's picture, as bytes. `:id` is a contact id, or a phone number or email.
  static func contactAvatar(
    _ request: APIRequestContext, contacts: ContactReader
  ) async throws -> RouteResult {
    let source = try await contacts.avatarSource(for: try request.requirePathParameter("id"))
    let asked = request.header("If-None-Match")
    if let tag = source.knownTag {
      let validation = CacheValidation.revalidated(tag)
      if validation.isSatisfied(byIfNoneMatch: asked) { return .notModified(validation) }
    }
    let avatar = try await contacts.avatar(from: source)
    let validation = CacheValidation.revalidated(avatar.tag)
    if validation.isSatisfied(byIfNoneMatch: asked) { return .notModified(validation) }
    return .cached(.bytes(avatar.data, contentType: avatar.contentType), validation)
  }

  /// Replaces a client-created contact's picture with the request body: the image's own
  /// bytes, not JSON and not base64, so the digest a client computes over its file is the
  /// `avatarHash` this answers with.
  static func contactAvatarUpload(
    _ request: APIRequestContext, contacts: ContactWriter
  ) async throws -> RouteResult {
    guard let image = request.body, !image.isEmpty else {
      throw BadRequest("the request body is empty: send the image's bytes as the body")
    }
    let contact = try await contacts.setAvatar(
      id: try request.requirePathParameter("id"), image: image)
    return .encoded(ContactInterface.serialize(avatarOf: contact))
  }
}
