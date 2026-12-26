//  RequestMetrics
//  Per-route request counters for the app's dashboard.

import Foundation

/// Per-route counters, kept in memory for the life of the process and read by the
/// composition's `ServerMetrics` for the app's dashboard. Not on the wire.
///
/// Bounded by the route table, which is a fixed size: deliberately keyed by the route
/// TEMPLATE rather than the resolved path, so `/message/abc` and `/message/def` are one
/// counter and an attacker cannot grow this by varying a path parameter.
package actor RequestMetrics {

  package struct Snapshot: Sendable {
    package let requests: Int
    package let errors: Int
    package let totalDuration: Duration
  }

  private var counters: [String: (requests: Int, errors: Int, duration: Duration)] = [:]

  package init() {}

  package func record(routeTemplate: String, duration: Duration, failed: Bool) {
    var entry = counters[routeTemplate] ?? (0, 0, .zero)
    entry.requests += 1
    if failed { entry.errors += 1 }
    entry.duration += duration
    counters[routeTemplate] = entry
  }

  package func snapshot() -> [String: Snapshot] {
    counters.mapValues {
      Snapshot(requests: $0.requests, errors: $0.errors, totalDuration: $0.duration)
    }
  }
}
