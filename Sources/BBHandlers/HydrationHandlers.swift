//  HydrationHandlers
//  `POST /api/v1/message/hydrate`: the other half of reference-v2.
//
//  Registered only when a non-legacy codec is enabled. A client on `legacy-v1` never needs
//  it, and an endpoint nobody calls is still an endpoint an attacker can.
//
//  Batched because notifications arrive in bursts: a group chat waking up produces a dozen at
//  once, and a dozen round trips on a phone radio is a materially worse experience than one.
//
//  See `docs/EVENTS.md`.

import BBEvents
import BBHTTPAPI
import BBInterfaces
import BBRouteContract
import BBSerialization
import Foundation

package enum HydrationHandlers {

  package static func register(
    into registry: inout HandlerRegistry, context: some InterfaceProviding
  ) {
    registry.register(.messageHydrate, reading: context) { request, interfaces in
      try await self.hydrate(request, interfaces: interfaces)
    }
  }

  private static func hydrate(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let hydration = try HydrationRequest(v1: try request.jsonBody())
    let results = try await interfaces.message.hydrate(
      guids: hydration.uniqueGUIDs, withAttachments: hydration.withAttachments)

    // A guid that no longer resolves is omitted rather than erroring the batch: a
    // message deleted between the notification and the hydration is normal, and failing
    // the whole request would lose the eleven that were fine.
    return .data(
      .array(interfaces.message.serialize(results, config: .full)),
      metadata: .object([
        "requested": .int(hydration.uniqueGUIDs.count),
        "returned": .int(results.count),
      ]))
  }
}
