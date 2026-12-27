//  ServerInputs
//  What the routes about this Mac, its account and the server itself read: the two `mac`
//  commands, the iCloud account and contact card, Messages in iCloud, the log tail, the
//  statistics totals and installing an update. The server's own scheduled messages are
//  `ScheduleInputs.swift`.

// MARK: - The machine

/// `POST mac/lock`.
package enum MacLockInput {
  package static let input = RouteInput(
    Self.self, body: .none("Locks this Mac's screen. That is the entire request."), [])
}

/// `POST mac/imessage/restart`.
package enum MacRestartMessagesInput {
  package static let input = RouteInput(
    Self.self, body: .none("Restarts Messages.app. Nothing to configure."), [])
}

// MARK: - The account

/// `POST icloud/account/alias`.
package enum IcloudChangeAliasInput {
  package static let alias = InputField.string("alias")
    .described(
      "The address to send from. Must be one that `GET icloud/account` reports: its "
        + "`aliases` and `vetted_aliases` are arrays of OBJECTS, and the value to send is an "
        + "entry's `Alias`."
    )
    .required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Changes which of this Apple Account's addresses outgoing messages are sent from. "
        + "Checked against the account's own alias list first: IMCore accepts an address "
        + "that is not on it, keeps sending from the old one, and reports nothing.",
      example: .obj([("alias", .string("someone@example.com"))])),
    [alias])
}

/// `GET icloud/contact`. An absent or empty `address` is the local user's own card.
package enum IcloudContactCardInput {
  package static let address = InputField.string("address", in: .query)
    .described(
      "Whose shared card to read: a phone number or email address. Omit it, or send it "
        + "empty, for this account's own card.")

  package static let input = RouteInput(Self.self, [address])
}

/// `GET /api/v2/icloud/contact`, read as the v1 route is.
package enum IcloudContactCardV2Input {
  package static let address = InputField.string("address", in: .query)
    .described(
      "Whose shared card to read: a phone number or email address. Omit it, or send it "
        + "empty, for this account's own card.")

  package static let input = RouteInput(Self.self, [address])
}

/// `POST /api/v2/icloud/sync`.
package enum IcloudStartSyncInput {
  package static let input = RouteInput(
    Self.self,
    body: .none("Sync Now takes no options: Messages decides what to fetch and what to send."),
    [])
}

// MARK: - The server

/// `GET server/logs`. Clamped to 1 through 10,000 by the handler.
package enum ServerLogsInput {
  package static let count = InputField.integer("count", .parseInt, in: .query)
    .described("Lines to return from the tail.", default: "100")

  package static let input = RouteInput(Self.self, [count])
}

/// `GET server/statistics/totals`.
package enum ServerStatTotalsInput {
  package static let only = InputField.string("only", in: .query)
    .described(
      "Comma-separated totals to count. Omit for all. Each is a full table scan, so naming "
        + "the one you need is worth doing on a large database.",
      allowed: ["handle", "message", "chat", "attachment"])

  package static let input = RouteInput(Self.self, [only])
}

/// `POST server/update/install`.
package enum ServerInstallUpdateInput {
  /// The reference's `isTruthyBool` over a query string.
  package static let wait = InputField.boolean("wait", .truthy, in: .query)
    .described(
      "Block until the download finishes rather than returning as soon as it starts.",
      default: "false")

  package static let input = RouteInput(
    Self.self,
    body: .none(
      "Installs the update `GET server/update/check` reported. `?wait=` is a query parameter: "
        + "it decides whether the response waits for the install or returns as soon as it "
        + "starts."),
    [wait])
}
