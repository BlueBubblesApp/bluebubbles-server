//  MediaInputs
//  What the media routes take: the group icon and contact sharing (the path alone), the
//  media statistics, and a conversation's background.

/// `DELETE chat/:guid/icon`.
package enum ChatRemoveGroupIconInput {
  package static let input = RouteInput(
    Self.self, body: .none("The conversation is the path. Removes the group photo."), [])
}

/// `POST chat/:guid/share/contact`.
package enum ChatShareContactInput {
  package static let input = RouteInput(
    Self.self,
    body: .none(
      "The conversation is the path. Shares this account's own contact card with it; ask "
        + "`GET :guid/share/contact/status` first, which says whether it is worth doing."),
    [])
}

/// `only`, on both media statistics routes.
package enum MediaStatisticsFields {
  package static let only = InputField.string("only", in: .query)
    .described(
      "Comma-separated categories to count. Omit for all.",
      allowed: ["image", "video", "audio", "location", "link", "other"])
}

/// `GET server/statistics/media`.
package enum ServerStatMediaInput {
  package static let only = MediaStatisticsFields.only

  package static let input = RouteInput(Self.self, [only])
}

/// `GET server/statistics/media/chat`.
package enum ServerStatMediaByChatInput {
  package static let only = MediaStatisticsFields.only

  package static let input = RouteInput(Self.self, [only])
}

/// `wait`, on the two background routes that can start a download: seconds, read as the
/// string the client sent and parsed as a number by the handler, which refuses `inf` and
/// `nan` and reads anything else that is not a number as absent.
package enum ChatBackgroundFields {
  package static let wait = InputField.string("wait", in: .query).documented(as: .number)

  /// Said on both routes, after each route's own sentence.
  static let refusal = " Capped at 30. `inf` or `nan` is a 400."
}

/// `GET chat/:guid/background`.
package enum ChatBackgroundInput {
  package static let wait = ChatBackgroundFields.wait
    .described(
      "Seconds to wait for a background that is not on this Mac yet to download before "
        + "answering. Absent answers at once." + ChatBackgroundFields.refusal)

  package static let input = RouteInput(Self.self, [wait])
}

/// `POST chat/:guid/background/fetch`.
package enum ChatFetchBackgroundInput {
  package static let wait = ChatBackgroundFields.wait
    .described(
      "Seconds to wait for the download before returning. Absent returns as soon as the "
        + "fetch is requested." + ChatBackgroundFields.refusal)

  package static let input = RouteInput(
    Self.self,
    body: .none("The conversation is the path. `?wait=` is a query parameter."),
    [wait])
}
