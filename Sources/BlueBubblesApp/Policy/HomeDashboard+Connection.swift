//  HomeDashboard+Connection
//  Home's connection tile, from the state the status strip reads.
//
//  Beside the app rather than with the rest of `HomeDashboard`, because the state it reads,
//  `ConnectionActivity`, is followed from the composition root's service health, and the
//  app core links no composition root.

import BlueBubblesAppCore

extension HomeDashboard {

  /// The connection tile, from the same state the status strip reads, so the two never
  /// disagree. Nil when there is no server, which reads as `-`.
  static func connectionTile(_ activity: ConnectionActivity?) -> Tile {
    switch activity {
    case .none: Tile(value: "-", tone: .informational)
    // "Available", not "Connected": a tunnel connects to something, Local Network does not,
    // and what both states share is that an address is published and the listener is up.
    case .connected(let method): Tile(value: "Available", detail: method, tone: .good)
    case .reconnecting(let method, _): Tile(value: "Reconnecting", detail: method, tone: .attention)
    case .unavailable(let method, let reason):
      // The reason, not only the method: "Local Network: it is switched off" is something
      // to act on, "Not running / Local Network" only looks like a fault.
      Tile(value: "Not running", detail: "\(method): \(reason)", tone: .attention)
    case .failed(let method, _): Tile(value: "Failed", detail: method, tone: .problem)
    }
  }
}
