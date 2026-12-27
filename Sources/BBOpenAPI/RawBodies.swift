//  RawBodies
//  The routes whose request body is a file's own bytes: no JSON, no form.
//
//  Read off the route table: such a route declares `BodyDocumentation.raw` on its
//  `RouteInput`, which says why it is neither of the other two. A route here is in neither
//  `RequestBodies` nor `MultipartBodies`, by construction, and `RequestBodyTests` holds that.

import BBHTTPAPI
import BBRouteContract

package enum RawBodies {

  /// One route's body: what the bytes are, and the media type a client labels them with.
  package typealias Upload = RawBodyDocumentation

  /// Every raw body, keyed by handler, from each route's input.
  package static let byHandler: [HandlerID: Upload] = RequestBodies.declared { input in
    guard case .raw(let upload) = input.body else { return nil }
    return upload
  }
}
