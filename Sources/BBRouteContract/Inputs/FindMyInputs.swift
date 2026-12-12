//  FindMyInputs
//  What the Find My routes read: the two refreshes that take nothing, refreshing one friend,
//  asking someone to share, and starting and stopping a share of this Mac's location.

/// `POST icloud/findmy/devices/refresh`.
package enum FindmyRefreshDevicesInput {
  package static let input = RouteInput(
    Self.self,
    body: .none(
      "Refreshes the Find My device cache. Rate limited, and a refresh that comes too soon "
        + "answers with the cached devices rather than an error."),
    [])
}

/// `POST icloud/findmy/friends/refresh`.
package enum FindmyRefreshFriendsInput {
  package static let input = RouteInput(
    Self.self,
    body: .none("Refreshes every friend's location. Rate limited, like the devices."), [])
}

/// `POST /api/v2/icloud/findmy/friend/refresh`.
package enum FindmyRefreshFriendInput {
  package static let address = InputField.string("address")
    .described("The friend to locate, as their handle appears in `GET icloud/findmy/friends`.")
    .required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Asks Apple for one friend's location now, rather than waiting for the next broadcast. "
        + "Rate limited: a refresh that comes too soon answers 200 with the CACHED location "
        + "and `metadata.refreshed` false, plus the seconds to wait.",
      example: .obj([("address", .string("+15551234567"))])),
    [address])
}

/// `POST /api/v2/icloud/findmy/friend/request`.
package enum FindmyRequestShareInput {
  package static let address = InputField.string("address")
    .described("Who to ask. A phone number or email address they use with Find My.")
    .required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Asks someone to share their location with this account. Answers as soon as the "
        + "invitation is sent; whether it is accepted happens on their device, minutes or "
        + "days later, so nothing here reports that it was.",
      example: .obj([("address", .string("+15551234567"))])),
    [address])
}

/// `POST /api/v2/icloud/findmy/sharing/start`, in a development build only.
package enum FindmyStartSharingInput {
  package static let chatGuid = InputField.string("chatGuid")
    .described(
      "The conversation to share with. Required even when `address` names one person: IMCore "
        + "uses the chat to pick which of this account's addresses the offer is sent from, "
        + "and there is no chat-less form of the call."
    )
    .required()
  package static let address = InputField.string("address")
    .described("One participant to share with. Absent shares with everyone in the chat.")
  /// Read as a string and checked against `FindMyShareDuration` by the handler.
  package static let duration = InputField.string("duration")
    .described(
      "`one-hour`, `until-end-of-day` or `indefinitely`. Defaults to `one-hour`. The three "
        + "IMCore accepts and no more: any other value produces an indefinite share, which is "
        + "not what a client asking for an hour meant.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Shares this Mac's location with a conversation, or with one person in it. Behind the "
        + "`findmy_location_sharing` feature switch: with it off the route answers 403 and "
        + "names the setting.",
      example: .obj([
        ("chatGuid", .string("iMessage;-;+15551234567")),
        ("duration", .string("one-hour")),
      ])),
    [chatGuid, address, duration])
}

/// `POST /api/v2/icloud/findmy/sharing/stop`, in a development build only.
package enum FindmyStopSharingInput {
  package static let chatGuid = InputField.string("chatGuid")
    .described("The conversation to stop sharing with.")
    .required()
  package static let address = InputField.string("address")
    .described(
      "One participant to stop sharing with. Absent stops sharing with everyone in the chat.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Stops sharing this Mac's location with a conversation, or with one person in it. "
        + "Behind the same feature switch as the start.",
      example: .obj([("chatGuid", .string("iMessage;-;+15551234567"))])),
    [chatGuid, address])
}
