//  ChatDatabaseRequirement
//  A handler that reads the message database is handed the interfaces, and its route says so.
//
//  The route table declares `.chatDatabase`, `ChatDatabaseStage` refuses before the handler runs,
//  and the handler is registered with `register(_:reading:_:)`, which hands it the interfaces. So
//  the refusal is decided once, in the table a reader checks, rather than by a check each handler
//  has to remember to open with. The refusal is `InterfaceError.unavailable`, whose projection is
//  the 503 envelope these routes always sent; `ChatDatabaseRequirementTests` holds it byte for
//  byte.

import BBHTTPAPI
import BBInterfaces

extension HandlerRegistry {

  /// Registers a handler that reads the message database, handing it the interfaces.
  ///
  /// The route serving `id` must declare `.chatDatabase`, so the router refuses a request
  /// before the handler runs when `chat.db` cannot be read; `ShippingHandlerRegistryTests`
  /// fails a registration whose route does not. The fetch here still refuses on its own, for a
  /// database that becomes unreadable between the stage and the handler.
  mutating func register(
    _ id: HandlerID,
    reading context: some InterfaceProviding,
    _ handler:
      @escaping @Sendable (APIRequestContext, ServerInterfaces) async throws -> RouteResult
  ) {
    register(id, requiring: .chatDatabase) { request in
      try await handler(request, try await context.requireInterfaces())
    }
  }
}

extension ChatDatabaseStage {

  /// The stage the router runs, asking `context` per request.
  package static func reading(_ context: some InterfaceProviding) -> ChatDatabaseStage {
    ChatDatabaseStage { _ = try await context.requireInterfaces() }
  }
}
