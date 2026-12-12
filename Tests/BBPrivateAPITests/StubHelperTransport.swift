//  StubHelperTransport
//  Records what was asked of the helpers and replies with whatever the test wants.
//
//  The transport is a protocol precisely so this can exist: `PrivateAPIClient` is the only
//  place in the server that knows each helper's action names and field spellings, and this
//  is the only way to assert them without Messages.app or FaceTime.app. It reports both
//  helpers connected, since the client never consults that and the wire suites for each app
//  share it.

import BBPrivateAPI
import BBPrivateAPIContract
import Foundation

actor StubHelperTransport: PrivateAPITransport {
  var connectedProcesses: Set<HelperHost> { Set(HelperHost.allCases) }

  private(set) var actions: [String] = []
  private(set) var payloads: [WireJSON] = []
  /// The deadline each request was made with, in order.
  private(set) var timeouts: [Duration] = []
  private var replies: [String: WireJSON] = [:]

  init(replies: [String: WireJSON] = [:]) { self.replies = replies }

  func start() async throws {}
  func stop() async {}

  /// The helper each request was addressed to, in order.
  private(set) var targets: [HelperHost] = []

  @discardableResult
  func request(
    action: String, data: WireJSON, timeout: Duration, to host: HelperHost
  ) async throws -> WireJSON? {
    actions.append(action)
    payloads.append(data)
    timeouts.append(timeout)
    targets.append(host)
    return replies[action]
  }

  nonisolated var events: AsyncStream<PrivateAPIEvent> { AsyncStream { $0.finish() } }

  var lastPayload: WireJSON? { payloads.last }
}
