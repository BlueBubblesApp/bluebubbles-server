//  HelperRoute
//  One helper action's handler: decode its request, make the call, encode its reply.
//
//  Both helpers' dispatches are an exhaustive switch from their action enum to one of these,
//  one line per action. The line names the request type, and the type is everything else
//  about the action: its fields, its reply and how both are encoded (`HelperRequest`, in the
//  contract). So a dispatch line cannot decode a field differently from how the server
//  encoded it, or answer in a shape the server does not read, because it never touches
//  either: it is handed the decoded request and returns the call's result.
//
//  `@MainActor` throughout, because everything a route calls talks to IMCore or
//  TelephonyUtilities, both of which trap off the main thread.

import BBPrivateAPIContract
import Foundation

package struct HelperRoute {
  /// The action this route handles, which must be the one it was found under.
  package let action: String
  private let run: @MainActor ([String: WireJSON]?) async throws -> WireObject

  /// A route for `Request`, whose `call` answers the request's reply.
  package init<Request: HelperRequest>(
    _ request: Request.Type, _ call: @escaping @MainActor (Request) async throws -> Request.Reply
  ) {
    action = Request.action.rawValue
    run = { payload in try await call(Request(payload: payload)).wire }
  }

  /// A route for `Request`, whose reply is success alone.
  package init<Request: HelperRequest>(
    _ request: Request.Type, _ call: @escaping @MainActor (Request) async throws -> Void
  ) where Request.Reply == NoReply {
    action = Request.action.rawValue
    run = { payload in
      try await call(Request(payload: payload))
      return NoReply().wire
    }
  }

  /// Runs `request`: decodes it, makes the call, encodes the reply.
  ///
  /// A request this route was not written for is refused rather than decoded as the wrong
  /// type: a dispatch line naming the wrong request type is a bug in this helper, and
  /// running it would carry out a different action from the one the server asked for.
  @MainActor
  package func callAsFunction(_ request: HelperProtocol.Request) async throws -> WireObject {
    guard request.action == action else {
      throw PrivateAPIError.protocolMismatch(
        "'\(request.action)' reached the handler for '\(action)'")
    }
    return try await run(request.data)
  }
}
