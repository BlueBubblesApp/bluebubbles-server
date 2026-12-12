//  NonJSONResponses
//  The routes that do not answer with the envelope, as the document describes them.
//
//  Read off the route table: each such route declares `response: .bytes(…)` or
//  `.noContent(…)` (`Sources/BBRouteContract/Responses/BinaryResponses.swift`), and a DEBUG
//  build refuses a handler that answers otherwise (`ResponseDeclarationCheck`), so the
//  document and the router cannot disagree about which routes send bytes.
//
//  See docs/api/README.md § What the document does and does not describe.

import BBHTTPAPI
import BBRouteContract

package enum NonJSONResponses {

  /// Routes whose 200 body is bytes, and what they send.
  package static let binary: [HandlerID: (contentType: String, description: String)] =
    RequestBodies.declaredResponses({ declaration in
      guard case .bytes(let contentType, let summary) = declaration else { return nil }
      return (contentType, summary)
    })

  /// Routes that speak JSON-RPC instead of the envelope, with the status the document
  /// describes for each and what it says about it.
  package static let jsonRPC: [HandlerID: (status: Int, description: String)] =
    RequestBodies.declaredResponses({ declaration in
      guard case .jsonRPC(let status, let summary) = declaration else { return nil }
      return (status, summary)
    })

  /// Routes whose success status is not 200, and why.
  package static let alternateSuccess: [HandlerID: (status: Int, description: String)] =
    RequestBodies.declaredResponses({ declaration in
      guard case .noContent(let status, let summary) = declaration else { return nil }
      return (status, summary)
    })
}
