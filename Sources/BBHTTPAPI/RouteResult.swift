//  RouteResult
//  What a controller hands back, and the signature every controller implements.
//
//  Wrapping into the envelope happens once, in `HTTPAPIBuilder.response(for:…)`, so a handler
//  never builds an envelope and the shape stays the same across every route.

import BBCore
import BBRouteContract
import Foundation

/// Signature every controller implements. Returning a `JSONValue` rather than a
/// `ResponseEnvelope` keeps controllers from having to know about the envelope at all:
/// wrapping happens once, in `HTTPAPIBuilder`, which is how the shape stays the same on every
/// route.
package typealias RouteHandler = @Sendable (APIRequestContext) async throws -> RouteResult

package enum RouteResult: Sendable {
  /// Wrapped in the standard envelope with status 200.
  ///
  /// `message` overrides the route's entry in `SuccessMessages`, for the handful of routes
  /// whose string depends on what they found: the theme and settings reads say
  /// "No theme found!" when `?name=` names nothing, and only the handler knows which.
  case data(JSONValue?, metadata: JSONValue? = nil, message: String? = nil)
  /// A v2 `ResponseShape` as `data`, wrapped like `.data`. The route declares the shape it
  /// answers with (`RouteDefinition.response`), the document's schema is generated from that
  /// type, and a DEBUG build refuses to send a different one (`ResponseDeclarationCheck`), so
  /// what a v2 route documents and what it sends are one type.
  case encoded(any ResponseShape, metadata: JSONValue? = nil)
  /// A v2 listing whose rows are a `ResponseShape`, as `data`, wrapped like `.data`. Built by
  /// `page(_:_:total:extra:)` over shapes, so a route declared `.list` answers with rows of the
  /// declared type, which a DEBUG build checks row by row (`ResponseDeclarationCheck`).
  case encodedList([any ResponseShape], metadata: JSONValue? = nil)
  /// 201 "No Data". POST /facetime/leave/:call_uuid, and nothing else.
  case noData
  /// A pre-built envelope, for the handful of routes that set their own status.
  case envelope(status: Int, ResponseEnvelope)
  /// Streamed from disk. Never buffered: a 500 MB video must not enter the heap.
  case file(path: String, filename: String?, contentType: String?)
  /// Raw bytes with a content type. Used by the avatar and blurhash routes.
  case bytes(Data, contentType: String)
  /// Another result with an `ETag` and a `Cache-Control` directive on it, for an answer a
  /// client keeps and asks for again. See `CacheValidation`.
  indirect case cached(RouteResult, CacheValidation)
  /// 304, no body: the copy the request named in `If-None-Match` is current. The handler
  /// decides it with `CacheValidation.isSatisfied(byIfNoneMatch:)` before doing the work.
  case notModified(CacheValidation)
  /// An answer that is not the envelope: its own status, its own headers, and a body sent as
  /// it is. For a route that speaks another protocol on this listener (JSON-RPC, on the MCP
  /// route), whose 202 with no body and 405 with `Allow` the envelope cannot express.
  ///
  /// Only a route declaring `ResponseDeclaration.jsonRPC` may answer with it;
  /// `ResponseDeclarationCheck` refuses it from any other, in every build, so no v1 or v2
  /// route can stop sending the envelope by returning this.
  ///
  /// `isRoutine` marks an answer to a question asked every few seconds that found nothing. It
  /// is left out of the audit log and the access log, which it would otherwise fill.
  case raw(
    status: Int, headers: [String: String] = [:], body: Data? = nil, contentType: String? = nil,
    isRoutine: Bool = false)

  package var isRoutine: Bool {
    if case .raw(_, _, _, _, let isRoutine) = self { return isRoutine }
    return false
  }
}

extension RouteResult {

  /// A listing: the rows as `data`, and the metadata every listing shares.
  ///
  /// `count` is always present. `offset` and `limit` come with a window, `total` when the
  /// route can count under the same filter. See `Page` for the keys and why the window is
  /// the clamped one. A list with no paging at all (pinned chats, pending Send Later
  /// messages) passes neither and answers `count` alone, which is the shape it had.
  ///
  /// - Parameter extra: route-specific keys beside the shared ones (the sticker shelves'
  ///   own totals). They cannot replace a shared key: the shared value wins, so a route
  ///   cannot report a count that disagrees with its rows.
  package static func page(
    _ items: [JSONValue], _ window: Page? = nil, total: Int? = nil,
    extra: [String: JSONValue] = [:], message: String? = nil
  ) -> RouteResult {
    .data(
      .array(items), metadata: listing(count: items.count, window, total: total, extra: extra),
      message: message)
  }

  /// A v2 listing of typed rows, with `page(_:_:total:extra:message:)`'s metadata. The rows
  /// stay shapes until the envelope is written, so the route's `.list` declaration can be
  /// held to them.
  package static func page(
    _ items: [some ResponseShape], _ window: Page? = nil, total: Int? = nil,
    extra: [String: JSONValue] = [:]
  ) -> RouteResult {
    .encodedList(
      items, metadata: listing(count: items.count, window, total: total, extra: extra))
  }

  /// The metadata every listing shares, beside the route's own keys.
  private static func listing(
    count: Int, _ window: Page?, total: Int?, extra: [String: JSONValue]
  ) -> JSONValue {
    var shared = window?.metadata(count: count, total: total) ?? ["count": .int(count)]
    if window == nil, let total { shared["total"] = .int(total) }
    return .object(extra.merging(shared) { $1 })
  }
}
