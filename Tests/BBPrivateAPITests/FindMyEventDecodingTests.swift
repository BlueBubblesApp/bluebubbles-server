//  FindMyEventDecodingTests
//  A `new-findmy-location` frame decodes to the friend the helper read, through the same
//  codec as the `findmy-friends` reply.
//
//  Flattened to `[String: String]`, the event turns `coordinates` into the text
//  `"[51.5,-0.12]"` and a boolean into `"false"`, and nothing downstream can read it. So it
//  carries a `FindMyFriend`, and a pushed position and a requested one are the same type by
//  the time the server sees them.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBPrivateAPIContract
import Foundation
import Testing

@testable import BBPrivateAPI

@Suite("FindMy event decoding")
struct FindMyEventDecodingTests {

  private static let friend = FindMyFriend(
    handle: "someone@example.com", isSharingWithMe: true, isFollowingMyLocation: true,
    location: FindMyLocation(
      latitude: 51.5, longitude: -0.12, horizontalAccuracy: 25, shortAddress: "Westminster",
      lastUpdated: Date(timeIntervalSince1970: 1_700_000_000), isLocatingInProgress: true,
      status: .live))

  /// The frame as the socket delivers it: the helper's `WireObject`, encoded and read back as
  /// the decoder's `[String: WireJSON]`.
  private func fields(_ payload: WireObject) throws -> [String: WireJSON] {
    try JSONDecoder().decode([String: WireJSON].self, from: JSONEncoder().encode(payload.json))
  }

  private func decode(_ fields: [String: WireJSON]) throws -> PrivateAPIEvent? {
    HelperEventDecoder.decode(try HelperEvent(name: .newFindMyLocation, fields: fields))
  }

  @Test("A pushed friend decodes to the friend the helper read")
  func roundTrips() throws {
    let event = try decode(try fields(Self.friend.wire))
    guard case .findMyLocationUpdated(let decoded)? = event else {
      Issue.record("decoded as \(String(describing: event))")
      return
    }
    #expect(decoded == Self.friend)
  }

  @Test("A friend with no position still decodes, as a friend with no position")
  func unlocatedRoundTrips() throws {
    let unlocated = FindMyFriend(
      handle: "someone@example.com", isSharingWithMe: true, isFollowingMyLocation: false)
    let event = try decode(try fields(unlocated.wire))
    guard case .findMyLocationUpdated(let decoded)? = event else {
      Issue.record("decoded as \(String(describing: event))")
      return
    }
    #expect(decoded == unlocated)
  }

  @Test("A frame naming nobody is dropped rather than cached under an empty handle")
  func noHandleIsDropped() throws {
    var payload = Self.friend.wire
    payload[.handle] = ""
    let event = try decode(try fields(payload))
    #expect(event == nil)
  }
}
