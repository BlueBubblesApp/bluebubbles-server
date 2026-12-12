//  PrivateAPIClient
//  The typed contract, expressed over whichever transport is connected.
//
//  This is the only place in the server that knows which helper request a contract method
//  maps to. Everything above it calls the role methods; everything below it moves bytes.
//
//  Each method builds the request its arguments describe (one `HelperRequest` type per
//  action, in the contract) and hands it to `PrivateAPITransport.perform(_:)`, which sends it
//  to the helper its type names within its budget and decodes the reply with the codec the
//  helper encoded it with. So no method here spells a field or reads a reply by hand: each
//  is the request and, where the role returns a bare value, the unwrapping of the reply.
//
//  The conformance is split by role, one extension per role in
//  `PrivateAPIClient+<Group>.swift`: `+Sending`, `+Messages`, `+Chats`, `+Account`,
//  `+FindMy` and `+FaceTime`. This file holds the type and the `PrivateAPIConnection` role.
//
//  See `.claude/docs/private-api.md`.

import BBPrivateAPIContract
import Foundation

package actor PrivateAPIClient: PrivateAPI {

  let transport: any PrivateAPITransport

  package init(transport: any PrivateAPITransport) {
    self.transport = transport
  }

  package func isConnected(to host: HelperHost) async -> Bool {
    await transport.isConnected(to: host)
  }

  package func reportedCapabilities(of host: HelperHost) async -> HelperCapabilityReport? {
    await transport.reportedCapabilities(of: host)
  }

  package nonisolated var events: AsyncStream<PrivateAPIEvent> {
    // The transport owns the stream; this is a pass-through so callers do not need to
    // know which transport is in play.
    let transport = transport
    return AsyncStream { continuation in
      let task = Task {
        for await event in await transport.events {
          continuation.yield(event)
        }
        continuation.finish()
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  // MARK: - Requests

  /// Sends `request` and answers its decoded reply. See `PrivateAPITransport.perform(_:)`.
  @discardableResult
  func perform<Request: HelperRequest>(_ request: Request) async throws -> Request.Reply {
    try await transport.perform(request)
  }
}
