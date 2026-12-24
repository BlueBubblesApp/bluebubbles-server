//  MCPEventSink
//  The MCP server's place on the event bus: what happens in a chat, noted for assistants to
//  hear of.
//
//  A sink of its own, beside webhooks and push and depending on neither, registered while the
//  MCP server runs. It takes the message's identifier from the event and nothing else: what
//  an assistant is told is read again through the MCP data source when it polls, because the
//  payload on the bus is the clients' and carries more than an assistant is shown.

import BBCore
import BBEvents
import BBMCP
import Foundation
import Logging

struct MCPEventSink: EventSink {

  let id = SinkID.mcp
  let source: any MCPDataSource
  let log: MCPEventLog
  let logger: Logger

  func accepts(_ event: ServerEvent) async -> Bool {
    event.name == .newMessage || event.name == .messageSendError
  }

  func deliver(_ event: ServerEvent) async throws {
    guard let messageID = event.fullPayload["guid"]?.stringValue else { return }
    do {
      guard let arrival = try await source.arrival(messageID) else { return }
      if event.name == .messageSendError {
        await log.recordFailure(arrival)
      } else {
        await log.record(arrival)
      }
    } catch {
      // Not rethrown: the bus would count it against the sink, and nothing would retry it.
      logger.warning(
        "Could not read a new message for assistants",
        metadata: ["error_type": .string("\(type(of: error))")])
    }
  }
}
