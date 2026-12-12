//  HydrationRequest+V1
//  `POST /api/v1/message/hydrate`'s body, read and checked into a `HydrationRequest`.
//
//  The limits are the request type's own (`validate()`, in BBEvents, which the socket shares);
//  this is where they are given the sentences the route answers with, so an in-process caller
//  is refused as the route refuses.

import BBCore
import BBEvents
import BBRouteContract
import Foundation

extension HydrationRequest {

  /// - Parameter body: the request's JSON body, nil when it has none.
  /// - Throws: `InterfaceError.invalidRequest` for no body, no GUIDs, or more than
  ///   `maximumGUIDs`, in that order.
  package init(v1 body: JSONValue?) throws {
    guard let body else {
      throw InterfaceError.invalidRequest("a JSON body with `guids` is required")
    }
    let values = RequestValues(body)
    self.init(
      guids: try values.read(MessageHydrateInput.guids) ?? [],
      withAttachments: try values.read(MessageHydrateInput.withAttachments) ?? false)
    do {
      try validate()
    } catch ValidationError.empty {
      throw InterfaceError.invalidRequest("`guids` must not be empty")
    } catch ValidationError.tooMany(let count, let limit) {
      throw InterfaceError.invalidRequest("asked for \(count) messages; the limit is \(limit)")
    }
  }
}
