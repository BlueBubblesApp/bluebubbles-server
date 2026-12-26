//  RecordingSink
//  An event sink that keeps what the bus delivered to it.
//
//  Three copies existed, each keeping a different slice (the names, the payloads, the
//  events) under a different name, and one of them called its list of whole events by the
//  name another used for a list of event names. This keeps all three, so a test reads the
//  one it asserts on.

import BBCore
import BBEvents

package actor RecordingSink: EventSink {
  package nonisolated let id: SinkID
  package nonisolated let projection: PayloadProjection

  /// Every event delivered, in order.
  package private(set) var events: [ServerEvent] = []
  /// Each delivered event's payload, in this sink's projection, taken at delivery.
  package private(set) var payloads: [JSONValue] = []
  private var delay: Duration?
  private var gate: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)?

  package init(id: SinkID, projection: PayloadProjection = .notification) {
    self.id = id
    self.projection = projection
  }

  package func accepts(_ event: ServerEvent) async -> Bool { true }

  package func deliver(_ event: ServerEvent) async throws {
    if let delay { try await Task.sleep(for: delay) }
    if let gate { for await _ in gate.stream {} }
    events.append(event)
    payloads.append(event.payload(for: projection))
  }

  /// Makes every later delivery take this long, to stand in for a slow subscriber.
  package func setDelay(_ duration: Duration?) { delay = duration }

  /// Holds every later delivery until `release()`: a subscriber that has not answered.
  ///
  /// For asserting that a caller does not wait on delivery without timing it. A time says
  /// how fast this Mac is; a delivery that cannot finish until the test says so makes the
  /// caller's return the proof, on any machine.
  package func hold() {
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    gate = (stream, continuation)
  }

  /// Lets every held delivery, and every later one, finish.
  package func release() {
    gate?.continuation.finish()
    gate = nil
  }

  /// The names of the events delivered, in order.
  package func names() -> [EventName] { events.map(\.name) }
}
