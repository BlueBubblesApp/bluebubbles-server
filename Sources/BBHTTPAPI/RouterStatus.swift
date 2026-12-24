//  RouterStatus
//  A handler's way to answer as the router would: a bare status, with no envelope and no body.
//
//  The envelope says which server is answering. A route a caller is not to learn about has to
//  answer exactly what a path this server does not have answers, or the difference is the
//  answer. `HTTPAPIBuilder.dispatch` turns this into Hummingbird's own error for the status,
//  the response an unmounted path gets, and `LandingPageTests` holds the two byte for byte.

import Foundation

package struct RouterStatus: LocalizedError, Sendable {
  package let code: Int

  package static let notFound = RouterStatus(code: 404)
  package static let forbidden = RouterStatus(code: 403)

  package var errorDescription: String? { "Answered with the router's own \(code)." }
}
