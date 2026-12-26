//  SendCache+Testing
//  Standing in for a send that is still running.

@testable import BBHandlers

extension SendCache {

  /// Claims `id` for a send still running, under a request no route makes, so a route's
  /// own request under the id is a DIFFERENT send.
  ///
  /// - Returns: true when nothing held the id, which is also how a test asks whether a
  ///   route gave its claim back.
  func holdInFlight(_ id: String) -> Bool {
    let claim = SendClaim(id, path: "/test/in-flight", fields: .null)
    if case .send = admit(claim, answering: Bool.self) { return true }
    return false
  }
}
