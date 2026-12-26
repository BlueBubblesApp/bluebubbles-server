//  PlaceholderHandlers
//  A controller for every route a test's hand-built registry does not care about.
//
//  Test support only. The shipping composition registers a real controller for every route
//  and refuses to start without one (`RunningServer.start`); `ShippingHandlerRegistryTests`
//  holds it to that. A test that stands a router up around one or two handlers still has to
//  satisfy the mount check for the rest of the table, and this is what does it.

import BBHTTPAPI
import BBSerialization

package enum PlaceholderHandlers {

  /// Registers a placeholder for every handler `groups` needs and `registry` lacks.
  /// - Returns: The handler IDs that got a placeholder.
  @discardableResult
  package static func fill(
    into registry: inout HandlerRegistry,
    groups: [RouteGroup]
  ) -> [HandlerID] {
    let missing = registry.missing(for: groups)
    for id in missing {
      registry.register(id) { _ in
        throw NotImplemented(handler: id.rawValue)
      }
    }
    return missing
  }
}

/// 501: a route the test did not register a controller for.
package struct NotImplemented: HTTPError {
  package let status = 501
  package let errorType = ErrorType.serverError
  package let responseMessage = ServerError().responseMessage
  package let errorMessage: String

  package init(handler: String) {
    self.errorMessage = "No controller is registered for this route in this test (\(handler))."
  }
}
