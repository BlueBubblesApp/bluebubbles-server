//  AdminInputs
//  What the server administration routes read: alerts on both versions, webhooks on both
//  versions, and the theme and settings backups.
//
//  The two restarts read nothing and are not declared.

import BBCore

// MARK: - Alerts

/// `GET server/alert`.
package enum ServerAlertsInput {
  /// Ten, not the listings' hundred: the v1 alert list is what a client polls for the
  /// newest few, and `AdminHandlers` defaults it there.
  package static let limit = PagingInput.limit
    .described("Maximum alerts to return, newest first.", default: "10")

  package static let input = RouteInput(Self.self, [limit])
}

/// `GET /api/v2/server/alert`.
package enum ServerAlertsV2Input {
  package static let limit = PagingInput.limit

  package static let input = RouteInput(Self.self, [limit])
}

/// `POST server/alert/read`.
package enum ServerMarkAlertReadInput {
  package static let ids = InputField.array("ids")
    .rules(.required, .array)
    .described(
      "The alerts to mark, as returned by `GET server/alert`. Numbers and strings are both "
        + "read, because clients send both."
    )
    .documented(as: .array(of: .integer))
    .required()
  /// Raw, because an id may be a number or a string.
  package static let id = InputField.value("id")
    .described("A single alert, accepted alongside `ids` and appended to it.")
    .documented(as: .integer)

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Marks server alerts read. An empty list is a 400, not \"mark everything\": the two "
        + "differ by one parse failure, and the wrong one of them is unrecoverable.",
      example: .obj([("ids", .array([.int(6), .int(7)]))])),
    [ids, id])
}

/// `POST /api/v2/server/alert/read`.
package enum ServerMarkAlertReadV2Input {
  package static let ids = InputField.array("ids")
    .described(
      "The alerts to mark, as returned by `GET server/alert`. Numbers and strings are both "
        + "read."
    )
    .documented(as: .array(of: .integer))
    .required()
  package static let id = InputField.value("id")
    .described("A single alert, appended to `ids`.")
    .documented(as: .integer)

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Marks server alerts read. The same request as the v1 route, on the v2 prefix, so a "
        + "client that started a flow on v2 never has to drop back to finish it.",
      example: .obj([("ids", .array([.int(6), .int(7)]))])),
    [ids, id])
}

// MARK: - Webhooks

/// `GET webhook`.
///
/// The reference validates `name` and the handler reads `url` and `id`: `name` is a rule
/// with nothing behind it here, and `id` carries no rule because the reference's (`number`)
/// is not one its validator knows. See the header of `ValidationRules.swift`.
package enum WebhookListInput {
  package static let url = InputField.string("url", in: .query)
    .described("Return only the webhook with this URL.")
  package static let id = InputField.integer("id", .parseInt, in: .query)
    .described("Return only the webhook with this id.")

  package static let input = RouteInput(
    Self.self, validates: .query,
    [url, id, InputDescriptor.rule("name", [.string], in: .query)])
}

/// The redirect and signing fields a webhook create and update share, as each documents
/// them: `follow_redirects` and `signingSecret` are the second spellings.
private enum WebhookFields {
  static let followRedirects = InputField.boolean("followRedirects")
    .aliased("follow_redirects")
  /// Raw: `null` removes the secret, and anything that is not a string is refused by the
  /// reader rather than read as absent.
  static let signingSecret = InputField.value("signing_secret")
    .aliased("signingSecret")
    .documented(as: .string)
}

/// `POST webhook`.
package enum WebhookCreateInput {
  package static let url = InputField.string("url")
    .rules(.required, .string)
    .described("Where to POST. Each delivery is a JSON body of `{\"type\": …, \"data\": …}`.")
    .required()
  /// Raw, because its shape is refused in the reference's own words.
  package static let events = InputField.value("events")
    .rules(.required, .array)
    .described(
      "The events to subscribe to, or `[\"*\"]` for all of them. Each name must be one the "
        + "server emits: `new-message`, `updated-message`, `message-send-error`, "
        + "`group-name-change`, `group-icon-changed`, `group-icon-removed`, "
        + "`participant-removed`, `participant-added`, `participant-left`, "
        + "`chat-read-status-changed`, `typing-indicator`, `scheduled-message-error`, "
        + "`server-update`, `new-server`, `new-findmy-location`, `hello-world`, "
        + "`incoming-facetime`, `ft-call-status-changed`, `imessage-alias-removed`, and the "
        + "six theme and settings backup events."
    )
    .documented(as: .array(of: .string))
    .required()
  package static let followRedirects = WebhookFields.followRedirects
    .described(
      "Follow a 3xx from the target. Defaults to false. `follow_redirects` is read too.")
  // swift-format-ignore: AlwaysUseLowerCamelCase
  package static let signing_secret = WebhookFields.signingSecret
    .described(
      "Sign every delivery with HMAC-SHA256 under this secret: an `x-bluebubbles-timestamp` "
        + "header in Unix seconds and `x-bluebubbles-signature: sha256=<hex>` over "
        + "`<timestamp>.<raw body>`. Absent leaves an existing webhook's secret alone; "
        + "`null` or an empty string removes it. Never returned: responses carry "
        + "`hasSigningSecret`. `signingSecret` is read too.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Registers a URL this server POSTs events to. An event name outside the list is "
        + "REFUSED rather than stored: a typo used to create a webhook that matched nothing, "
        + "fired never, and said so nowhere.",
      example: .obj([
        ("url", .string("https://example.com/bluebubbles")),
        (
          "events",
          .array([
            .string("new-message"), .string("updated-message"),
            .string("message-send-error"),
          ])
        ),
        ("followRedirects", .bool(false)),
      ])),
    [url, events, followRedirects, signing_secret])
}

/// `PUT /api/v2/webhook/:id`. Every field is optional and absent leaves it as it is.
package enum WebhookUpdateInput {
  package static let url = InputField.string("url")
    .described("A new destination. Absent leaves the current one.")
  package static let events = InputField.value("events")
    .described(
      "A new subscription list, replacing the old one. Absent leaves it; an empty array is "
        + "a real value and subscribes to nothing. Names are validated exactly as on the "
        + "create."
    )
    .documented(as: .array(of: .string))
  package static let followRedirects = WebhookFields.followRedirects
    .described("Change the redirect policy. Absent leaves it. `follow_redirects` is read too.")
  // swift-format-ignore: AlwaysUseLowerCamelCase
  package static let signing_secret = WebhookFields.signingSecret
    .described(
      "Replace the signing secret. Absent leaves it; `null` or an empty string stops "
        + "signing. `signingSecret` is read too.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Changes a registered webhook. Every field is optional and ABSENT MEANS LEAVE IT: a "
        + "body carrying only `events` must not blank the URL, and a client re-registering "
        + "after a reinstall must not disarm a switch the operator set.",
      example: .obj([
        ("url", .string("https://example.com/bluebubbles/v2")),
        ("events", .array([.string("*")])),
      ]),
      required: false),
    [url, events, followRedirects, signing_secret])
}

/// `DELETE webhook/:id`.
package enum WebhookDeleteInput {
  package static let input = RouteInput(
    Self.self, body: .none("The webhook is `:id` in the path."), [])
}

// MARK: - Backups

/// The reference's `name` rules on a backup write, shared by the theme and settings routes
/// exactly as its validators share them.
private enum BackupFields {
  static let name = InputField.string("name").rules(.required, .string, .min(3), .max(50))
  /// Stored and handed back as sent, whatever its shape.
  static let data = InputField.value("data").rules(.required)
}

/// `GET backup/theme`.
package enum BackupGetThemeInput {
  package static let name = InputField.string("name", in: .query)
    .described(
      "Fetch one theme instead of all: `data` is that theme as an object, not an array, and "
        + "is absent when no theme has the name.")

  package static let input = RouteInput(Self.self, [name])
}

/// `GET backup/settings`.
package enum BackupGetSettingsInput {
  package static let name = InputField.string("name", in: .query)
    .described(
      "Fetch one settings backup instead of all: `data` is that backup as an object, not an "
        + "array, and is absent when none has the name.")

  package static let input = RouteInput(Self.self, [name])
}

/// `POST backup/theme`.
package enum BackupCreateThemeInput {
  package static let name = BackupFields.name
    .described(
      "What the backup is called, 3 to 50 characters. The key a client reads it back by, and "
        + "the key a replace matches on."
    )
    .required()
  package static let data = BackupFields.data
    .described(
      "The theme itself, in whatever shape the client uses. Required, and not inspected."
    )
    .required()

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Stores a named theme for clients to sync. `data` is what is stored, and it is what "
        + "`GET backup/theme` hands back, with `name` added when the document has none of "
        + "its own. Its shape is the client's to decide. Posting an existing name replaces it.",
      example: .obj([
        ("name", .string("Midnight")),
        (
          "data",
          .obj([
            ("name", .string("Midnight")),
            ("primaryColor", .string("#5B8DEF")),
            ("surfaceColor", .string("#101114")),
          ])
        ),
      ])),
    [name, data])
}

/// `POST backup/settings`.
package enum BackupCreateSettingsInput {
  package static let name = BackupFields.name
    .described("What the backup is called, 3 to 50 characters.")
    .required()
  package static let data = BackupFields.data
    .described(
      "The settings themselves, in whatever shape the client uses. Required, and not "
        + "inspected."
    )
    .required()

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Stores a named client settings backup. As with themes, `data` is stored and handed "
        + "back, with `name` added when the document has none of its own; posting an "
        + "existing name replaces it.",
      example: .obj([
        ("name", .string("Pixel 9")),
        (
          "data",
          .obj([
            ("name", .string("Pixel 9")),
            ("autoStart", .bool(true)),
            ("sendDelay", .int(0)),
          ])
        ),
      ])),
    [name, data])
}

/// `DELETE backup/theme`. The name is read from the body, where the reference's validator
/// requires it: a name sent only in the query string is refused before the handler runs.
package enum BackupDeleteThemeInput {
  package static let name = BackupFields.name
    .described(
      "The theme to delete, 3 to 50 characters. In the body: a name in the query string "
        + "alone is a 400."
    )
    .required()

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Deletes one named theme. The name is REQUIRED: a nameless delete used to remove every "
        + "theme the user had, and the reference has never allowed one.",
      example: .obj([("name", .string("Midnight"))])),
    [name])
}

/// `DELETE backup/settings`. Read as the theme delete is.
package enum BackupDeleteSettingsInput {
  package static let name = BackupFields.name
    .described(
      "The backup to delete, 3 to 50 characters. In the body, as on the theme delete."
    )
    .required()

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Deletes one named settings backup. The name is REQUIRED, for the same reason the "
        + "theme delete requires one.",
      example: .obj([("name", .string("Pixel 9"))])),
    [name])
}
