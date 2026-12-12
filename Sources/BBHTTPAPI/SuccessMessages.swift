//  SuccessMessages
//  The envelope's `message` field, per route.
//
//  `{status, message, data?, metadata?}`, and `message` is not decorative. About forty of the
//  reference's routes pass their own string to `new Success(...)`; the rest fall through to
//  `ResponseMessages.SUCCESS`, and a route that falls through by mistake answers "Success"
//  where every client that has talked to a BlueBubbles server was given `"Ping received!"`.
//
//  DECLARED ON THE ROUTE (`RouteDefinition.message`), and read off the route table here, so a
//  route and its message are one edit and a message cannot be keyed by a handler id no route
//  carries. The strings are transcribed from the reference's routers, oddities included:
//  "Successfully restart the Messages App!" is ungrammatical and "Successfully fetched
//  theme(s)!" carries the parenthetical, and both are what clients receive.
//  `SuccessMessageTests` asserts them against an independent transcription, and
//  `RouteInputTests` that routes sharing a handler say the same thing.
//
//  A route whose message is CONDITIONAL passes `message:` on the result itself for the case
//  the route's own does not cover, because only the handler knows which case it is in: the
//  theme read says "No theme found!" when `?name=` names nothing, and its declared message
//  otherwise, an empty list included.
//
//  See `.claude/docs/api.md`.

import Foundation

package enum SuccessMessages {

  /// Handler ID to envelope message, from every route that declares one. Absent means
  /// "Success".
  package static let byHandler: [HandlerID: String] = {
    var messages: [HandlerID: String] = [:]
    for route in RouteTable.everyRoute where messages[route.handlerID] == nil {
      if let message = route.message { messages[route.handlerID] = message }
    }
    return messages
  }()

  /// The message for a route, or nil to use the default.
  package static func message(for handler: HandlerID) -> String? {
    byHandler[handler]
  }
}
