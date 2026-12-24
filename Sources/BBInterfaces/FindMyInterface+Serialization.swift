//  FindMyInterface+Serialization
//  The FindMy routes' wire shapes, and the device cache they read.
//
//  THE WIRE FORMAT OF `friends` IS FROZEN. `GET icloud/findmy/friends` and its refresh answer
//  with the previous server's `FindMyLocationItem` shape (`serialize(v1:name:)`); the
//  additive routes answer with the contract's own naming as a `ResponseShape`
//  (`FindMyResponses`), built by `serialize(_:)`.
//
//  Here rather than in the handlers so the app and the tests reach the projection the routes
//  send, and so a handler stays parse, call, serialize.

import BBCore
import BBPrivateAPIContract
import BBRouteContract
import BBSettings
import BBSystem
import Foundation

extension FindMyInterface {

  // MARK: - Devices

  /// The device cache as both device routes answer it: parsed where it is readable, and
  /// `null` where it is encrypted, absent, unreadable or not JSON.
  ///
  /// Version-gated before the read, the way the reference is, because an encrypted cache
  /// is a binary plist and a parse of it fails with an `NSCocoaErrorDomain` string that a
  /// client reads as a broken server. The parameters exist for the tests.
  package static func cachedDevices(
    encrypted: Bool = FindMy.cacheIsEncrypted,
    read: () throws -> Data = { try FindMy.read(.devices) }
  ) -> JSONValue {
    guard !encrypted else { return .null }
    guard let data = try? read(), let parsed = try? JSONValue.parse(data) else { return .null }
    return parsed
  }

  /// When FindMy last wrote its device cache, or nil when it cannot be read.
  ///
  /// There is no way to make FindMy refresh that cache from outside the app, so the refresh
  /// route reports how old it is instead, and a client can tell a stale answer from a fresh
  /// one. `try?` because an unreadable cache is reported as no date, which is the answer.
  package static func devicesCachedAt() -> Date? {
    try? FileManager.default.attributesOfItem(
      atPath: FindMy.cacheDirectory.appendingPathComponent(FindMy.Cache.devices.rawValue).path
    )[.modificationDate] as? Date
  }

  // MARK: - Friends

  /// The previous server's `FindMyLocationItem`, field for field.
  ///
  /// Kept exactly, including the parts that look wrong: `coordinates` is a bare
  /// `[latitude, longitude]` array rather than a named pair, and the keys are snake_case
  /// where the rest of this API is camelCase. Clients read these spellings, so they are the
  /// contract.
  ///
  /// The TYPES are the contract too, and the reference's own declaration of them is wrong
  /// in one place. It declares `is_locating_in_progress: 0 | 1`, but the value a
  /// client ever received was built by the Objective-C helper as `[NSNumber numberWithBool:]`,
  /// which `NSJSONSerialization` writes as `true` / `false`. The Flutter client reads it into
  /// a `bool`, so `0` / `1` here failed its parse of the whole friends list, shown as
  /// "Something went wrong!", and it stopped before fetching devices. `last_updated` is
  /// `round(seconds) * 1000` in that helper, a whole number, which `JSONValue` writes without
  /// a fraction either way.
  ///
  /// `title` NAMES THE PERSON; `subtitle` names the place. The Objective-C helper copied both
  /// off `FMFLocation`, whose `title` is its handle's pretty name, the identifier itself when
  /// no contact matches, and whose `subtitle` is its `label` or, without one, its short
  /// address. Measured against FMF.framework with a made-up handle. The Flutter client shows
  /// `title` as the friend's NAME whenever the handle is not one it has a chat with
  /// (`handle?.displayName ?? title` in its friend list tile, and the map marker's avatar in
  /// its FindMy controller). A place label in `title` therefore lists everyone the client
  /// cannot resolve as a city with a blank avatar.
  /// `name` is the contact's, looked up by the caller (`serialize(v1:)`) so this stays a
  /// pure projection; without one, the handle is what `FMFLocation` answered too.
  ///
  /// A friend with no fix still appears, with `[0, 0]`. That is the previous server's
  /// behavior and it is load-bearing in the other direction: dropping the entry would hide
  /// someone who IS sharing but has not been located yet.
  package static func serialize(v1 friend: FindMyFriend, name: String? = nil) -> JSONValue {
    let location = friend.location
    return .object([
      "handle": .string(friend.handle),
      "coordinates": .array([
        .double(location?.latitude ?? 0),
        .double(location?.longitude ?? 0),
      ]),
      "long_address": location?.longAddress.map(JSONValue.string) ?? .null,
      "short_address": location?.shortAddress.map(JSONValue.string) ?? .null,
      "subtitle": (location?.label ?? location?.shortAddress).map(JSONValue.string) ?? .null,
      "title": .string(name ?? friend.handle),
      "last_updated": .int(
        location?.lastUpdated.map { Int($0.epochMilliseconds(rounded: .toNearestOrAwayFromZero)) }
          ?? 0
      ),
      "is_locating_in_progress": .bool(location?.isLocatingInProgress ?? false),
      "status": .string(legacyStatus(location?.status)),
    ])
  }

  /// `unknown` has no legacy spelling. Reported as `shallow`, which is what the previous
  /// server calls "we have a position and cannot vouch for how it was obtained": the
  /// closest true statement, and the one that does not make a client treat a real fix as a
  /// precise one.
  fileprivate static func legacyStatus(_ status: FindMyLocationStatus?) -> String {
    switch status {
    case .legacy: "legacy"
    case .live: "live"
    default: "shallow"
    }
  }

  /// The additive routes' shape: the contract's own field names, nothing inherited.
  ///
  /// A location's fields are omitted rather than nulled when IMCore did not report them, and
  /// the coordinates when there is no fix: `(0, 0)` is IMCore's way of saying "not located",
  /// and a client that reads it as a coordinate drops a pin in the Gulf of Guinea.
  package static func serialize(_ friend: FindMyFriend) -> FindMyFriendResponse {
    FindMyFriendResponse(
      handle: friend.handle, isSharingWithMe: friend.isSharingWithMe,
      isFollowingMyLocation: friend.isFollowingMyLocation,
      location: friend.location.map { location in
        let located = location.hasCoordinates
        return FindMyLocationResponse(
          isLocatingInProgress: location.isLocatingInProgress,
          status: location.status.rawValue,
          latitude: located ? location.latitude : nil,
          longitude: located ? location.longitude : nil,
          horizontalAccuracy: location.horizontalAccuracy, altitude: location.altitude,
          shortAddress: location.shortAddress, longAddress: location.longAddress,
          label: location.label,
          lastUpdated: location.lastUpdated.map {
            Int($0.epochMilliseconds(rounded: .toNearestOrAwayFromZero))
          })
      })
  }

  /// The `metadata` a gated refresh answers with: `refreshed`, and when it was refused, how
  /// long until the next refresh is allowed. Refused politely rather than as an error, which
  /// would make a client retry straight into the limiter.
  package static func refreshMetadata(retryAfter: Duration?) -> JSONValue {
    guard let retryAfter else { return .object(["refreshed": .bool(true)]) }
    return .object([
      "refreshed": .bool(false),
      "retry_after_seconds": .int(Int(retryAfter.seconds.rounded(.up))),
    ])
  }

  // MARK: - Status

  /// What `findmy/status` answers with: FindMy's own state and every FindMy feature flag,
  /// with the reason each is off.
  ///
  /// Reported here rather than in `server/info`, which is diffed against the previous
  /// server's response in both directions: an added key fails that check exactly as a
  /// missing one does. The active device is worth surfacing: when the account's sharing
  /// device is a phone rather than this Mac, a share started here still transmits the phone's
  /// position, and a client showing "sharing your Mac's location" would be wrong.
  package static func serialize(
    _ status: FindMyStatus, features: [FeatureFlag: Bool]
  ) -> FindMyStatusResponse {
    FindMyStatusResponse(
      available: status.isAvailable, provisioned: status.isProvisioned,
      restricted: status.isRestricted, sharingDisabled: status.isSharingDisabled,
      backend: status.backend.rawValue,
      activeDevice: status.activeDevice.map {
        FindMyDeviceResponse(name: $0.name, isThisDevice: $0.isThisDevice)
      },
      features: ResponseMap(
        Dictionary(
          uniqueKeysWithValues: features.map { flag, enabled in
            // The reason, verbatim from the flag: a client can show it as-is when
            // explaining why a control is missing.
            (
              flag.id,
              FindMyFeatureResponse(
                enabled: enabled, summary: flag.summary, reason: flag.rationale)
            )
          })))
  }
}
