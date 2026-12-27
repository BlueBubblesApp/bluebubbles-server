//  HandlerRegistry
//  Which controller answers which route, and the error a mismatch raises at mount time.

import BBCore
import Foundation

/// Maps `HandlerID` to an implementation.
///
/// A route with no registered handler is a hard failure at mount time, not a 404 at runtime.
/// That is how the route table stays honest: adding a route to the table without writing its
/// controller refuses to start rather than quietly serving a 404 that looks like a client
/// bug.
package struct HandlerRegistry: Sendable {

  private var handlers: [HandlerID: RouteHandler] = [:]
  /// What each handler relies on the router having checked, as it was registered.
  private var requirements: [HandlerID: RouteRequirements] = [:]

  package init() {}

  /// - Parameter requiring: what this handler relies on the route declaring, so a stage has
  ///   refused the request before the handler runs when it does not hold. Compared with the
  ///   table by `undeclaredRequirements(for:)`.
  package mutating func register(
    _ id: HandlerID, requiring: RouteRequirements = [], _ handler: @escaping RouteHandler
  ) {
    handlers[id] = handler
    requirements[id] = requiring
  }

  package func handler(for id: HandlerID) -> RouteHandler? { handlers[id] }

  /// Handlers registered as relying on a requirement that a route serving them does not
  /// declare, on the route or its group.
  ///
  /// Such a handler is not unsafe (one that is handed the interfaces still refuses without
  /// them) but its refusal is no longer the table's, which is the thing the declaration is
  /// for: a reader of the route table would see a route that reads `chat.db` declaring
  /// nothing.
  package func undeclaredRequirements(for groups: [RouteGroup]) -> [HandlerID] {
    var seen = Set<HandlerID>()
    for route in RouteTable.resolve(groups) {
      guard let needed = requirements[route.handlerID], !needed.isEmpty else { continue }
      if !route.requirements.isSuperset(of: needed) { seen.insert(route.handlerID) }
    }
    return seen.sorted { $0.rawValue < $1.rawValue }
  }

  /// Handler IDs the table references that nothing has registered.
  package func missing(for groups: [RouteGroup]) -> [HandlerID] {
    var seen = Set<HandlerID>()
    for group in groups {
      for route in group.routes where handlers[route.handlerID] == nil {
        seen.insert(route.handlerID)
      }
    }
    return seen.sorted { $0.rawValue < $1.rawValue }
  }
}

package enum HTTPMountError: BBError, CustomStringConvertible {
  case unregisteredHandlers([HandlerID])
  case unrecognizedMethod(method: String, path: String)
  /// Routes that authenticate with an MCP access token, on a builder given no MCP stage.
  case mcpStageMissing([HandlerID])

  package var description: String {
    switch self {
    case .mcpStageMissing(let ids):
      "No MCP stage to authenticate: \(ids.map(\.rawValue).joined(separator: ", "))"
    case .unregisteredHandlers(let ids):
      "No handler registered for: \(ids.map(\.rawValue).joined(separator: ", "))"
    case .unrecognizedMethod(let method, let path):
      "Route \(path) declares HTTP method '\(method)', which is not a valid method"
    }
  }
}

extension HTTPMountError {
  package var code: String {
    switch self {
    case .unregisteredHandlers: "http.unregistered_handlers"
    case .unrecognizedMethod: "http.unrecognized_method"
    case .mcpStageMissing: "http.mcp_stage_missing"
    }
  }

  package var domain: Subsystem { .http }

  /// A programming error caught at mount time. It stops the server starting, which is the
  /// point: a route in the contract with no controller behind it reads to a client as a
  /// client bug.
  package var severity: Severity { .critical }

  package var title: String { "The route table and the controllers disagree" }

  package var body: String { description }
}
