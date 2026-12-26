//  FindMyResponses
//  What the v2 Find My routes answer with: FindMy's state on this Mac, one friend's location,
//  and the acknowledgments of a share request and of starting or stopping a share.
//
//  A friend's location LEAVES OUT what IMCore did not report (coordinates, accuracy, the
//  addresses, the label, the time), rather than sending `null`: `(0, 0)` is IMCore's way of
//  saying "not located", and a client that reads a present coordinate as a position drops a
//  pin in the Gulf of Guinea. A friend with no location at all has `location: null`.

/// The device the account shares its location from.
package struct FindMyDeviceResponse: ResponseShape {
  package let name: String?
  package let isThisDevice: Bool

  package init(name: String?, isThisDevice: Bool) {
    self.name = name
    self.isThisDevice = isThisDevice
  }

  package static let example = Self(name: "BB Mac", isThisDevice: true)

  package static let fieldDescriptions = [
    "name": "The device's name. Null when FindMy does not report one.",
    "is_this_device":
      "Whether it is this Mac. When it is a phone, a share started here still transmits "
      + "the phone's position.",
  ]
}

/// One Find My feature switch, and why it is off when it is.
package struct FindMyFeatureResponse: ResponseShape {
  package let enabled: Bool
  package let summary: String
  package let reason: String

  package init(enabled: Bool, summary: String, reason: String) {
    self.enabled = enabled
    self.summary = summary
    self.reason = reason
  }

  package static let example = Self(
    enabled: true, summary: "Enhanced Find My",
    reason: "Adds Find My status, per-person location refresh, and location-share requests.")

  package static let fieldDescriptions = [
    "enabled": "Whether the switch is on.",
    "summary": "The switch's name, for a person.",
    "reason": "What it enables and why it is off by default, verbatim from the switch.",
  ]
}

/// FindMy's state on this Mac, and every Find My feature switch.
package struct FindMyStatusResponse: ResponseShape {
  package let available: Bool
  package let provisioned: Bool
  package let restricted: Bool
  package let sharingDisabled: Bool
  package let backend: String
  package let activeDevice: FindMyDeviceResponse?
  package let features: ResponseMap<FindMyFeatureResponse>

  package init(
    available: Bool, provisioned: Bool, restricted: Bool, sharingDisabled: Bool,
    backend: String, activeDevice: FindMyDeviceResponse?,
    features: ResponseMap<FindMyFeatureResponse>
  ) {
    self.available = available
    self.provisioned = provisioned
    self.restricted = restricted
    self.sharingDisabled = sharingDisabled
    self.backend = backend
    self.activeDevice = activeDevice
    self.features = features
  }

  package static let example = Self(
    available: true, provisioned: true, restricted: false, sharingDisabled: false,
    backend: "findmy-locate", activeDevice: FindMyDeviceResponse.example,
    features: ResponseMap(["findmy_enhanced": FindMyFeatureResponse.example]))

  package static let fieldDescriptions = [
    "available": "Whether FindMy can be asked anything on this Mac.",
    "provisioned": "Whether the account is set up for FindMy.",
    "restricted": "Whether FindMy is restricted, by Screen Time or a profile.",
    "sharing_disabled": "Whether location sharing is switched off for the account.",
    "backend": "Which mechanism answers: `findmy-locate`, `legacy-fmf` or `none`.",
    "active_device": "The device the account shares from. Null when FindMy names none.",
    "features": "Every Find My feature switch by id, with why each is off when it is.",
  ]
}

/// Where a friend is, as far as FindMy knows.
package struct FindMyLocationResponse: ResponseShape {
  package let isLocatingInProgress: Bool
  package let status: String
  @OmittedWhenNil package var latitude: Double?
  @OmittedWhenNil package var longitude: Double?
  @OmittedWhenNil package var horizontalAccuracy: Double?
  @OmittedWhenNil package var altitude: Double?
  @OmittedWhenNil package var shortAddress: String?
  @OmittedWhenNil package var longAddress: String?
  @OmittedWhenNil package var label: String?
  @OmittedWhenNil package var lastUpdated: Int?

  package init(
    isLocatingInProgress: Bool, status: String, latitude: Double?, longitude: Double?,
    horizontalAccuracy: Double?, altitude: Double?, shortAddress: String?,
    longAddress: String?, label: String?, lastUpdated: Int?
  ) {
    self.isLocatingInProgress = isLocatingInProgress
    self.status = status
    self.latitude = latitude
    self.longitude = longitude
    self.horizontalAccuracy = horizontalAccuracy
    self.altitude = altitude
    self.shortAddress = shortAddress
    self.longAddress = longAddress
    self.label = label
    self.lastUpdated = lastUpdated
  }

  package static let example = Self(
    isLocatingInProgress: false, status: "live", latitude: 38.9, longitude: -77.03,
    horizontalAccuracy: 12.5, altitude: 20, shortAddress: "Washington",
    longAddress: "Washington, DC", label: "Work", lastUpdated: 1_788_396_119_000)

  package static let fieldDescriptions = [
    "is_locating_in_progress": "Whether FindMy is fetching a fresher fix right now.",
    "status": "How the fix was obtained: `live`, `legacy`, `shallow` or `unknown`.",
    "latitude": "Degrees. Absent when there is no fix: never `0` for one.",
    "longitude": "Degrees. Absent when there is no fix.",
    "horizontal_accuracy": "The fix's radius, in meters. Absent when not reported.",
    "altitude": "Meters. Absent when not reported.",
    "short_address": "The place, briefly. Absent when not reported.",
    "long_address": "The place, in full. Absent when not reported.",
    "label": "The person's own name for the place (`Work`). Absent when there is none.",
    "last_updated": "When the fix was taken, in epoch milliseconds. Absent when not reported.",
  ]
}

/// One person sharing their location, or being asked to.
package struct FindMyFriendResponse: ResponseShape {
  package let handle: String
  package let isSharingWithMe: Bool
  package let isFollowingMyLocation: Bool
  package let location: FindMyLocationResponse?

  package init(
    handle: String, isSharingWithMe: Bool, isFollowingMyLocation: Bool,
    location: FindMyLocationResponse?
  ) {
    self.handle = handle
    self.isSharingWithMe = isSharingWithMe
    self.isFollowingMyLocation = isFollowingMyLocation
    self.location = location
  }

  package static let example = Self(
    handle: "someone@example.com", isSharingWithMe: true, isFollowingMyLocation: false,
    location: FindMyLocationResponse.example)

  package static let fieldDescriptions = [
    "handle": "The person's address.",
    "is_sharing_with_me": "Whether they share their location with this account.",
    "is_following_my_location": "Whether this account shares its location with them.",
    "location": "Where they are. Null when FindMy has no location for them at all.",
  ]
}

/// A share request, sent.
package struct FindMyShareRequestedResponse: ResponseShape {
  package let requested: Bool
  package let address: String

  package init(address: String) {
    self.requested = true
    self.address = address
  }

  package static let example = Self(address: "someone@example.com")

  package static let fieldDescriptions = [
    "requested":
      "Always true: the invitation went. Whether it is accepted happens on their device, "
      + "later, and nothing here can say.",
    "address": "Who was asked.",
  ]
}

/// A location share, started.
package struct FindMySharingStartedResponse: ResponseShape {
  package let sharing: Bool
  package let duration: String

  package init(duration: String) {
    self.sharing = true
    self.duration = duration
  }

  package static let example = Self(duration: "one-hour")

  package static let fieldDescriptions = [
    "sharing": "Always true: this Mac's location is being shared.",
    "duration": "For how long: `one-hour`, `until-end-of-day` or `indefinitely`.",
  ]
}

/// A location share, stopped.
package struct FindMySharingStoppedResponse: ResponseShape {
  package let sharing: Bool

  package init() { self.sharing = false }

  package static let example = Self()

  package static let fieldDescriptions = [
    "sharing": "Always false: this Mac's location is no longer shared with them."
  ]
}

extension ResponseDeclaration {
  /// What `GET icloud/findmy/status` answers with.
  package static let findmyStatus = Self.object(
    FindMyStatusResponse.self,
    summary:
      "FindMy's state on this Mac and every Find My feature switch. Answered without the "
      + "Private API: it is the call that says whether the rest can work.")

  /// What `POST icloud/findmy/friend/refresh` answers with.
  package static let findmyRefreshFriend = Self.object(
    FindMyFriendResponse.self,
    summary:
      "The friend's location after asking FindMy for a fresh one. Refreshes are rate "
      + "limited: a refused one answers the cached location with `metadata.refreshed` false "
      + "and `metadata.retry_after_seconds`.")

  /// What `POST icloud/findmy/friend/request` answers with.
  package static let findmyRequestShare = Self.object(
    FindMyShareRequestedResponse.self,
    summary: "That the request to share went. No location comes back.")

  /// What `POST icloud/findmy/sharing/start` answers with.
  package static let findmyStartSharing = Self.object(
    FindMySharingStartedResponse.self,
    summary: "That this Mac's location is being shared, and for how long.")

  /// What `POST icloud/findmy/sharing/stop` answers with.
  package static let findmyStopSharing = Self.object(
    FindMySharingStoppedResponse.self, summary: "That this Mac's location is no longer shared.")
}
