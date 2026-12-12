//  FaceTimeInputs
//  What the FaceTime routes read: the three inherited ones, links, calls, admission, the call
//  log, and the commands that take nothing.
//
//  A route whose call or conversation is in its path reads nothing else and declares only
//  why it has no body.

// MARK: - Inherited

/// `POST facetime/session`.
package enum FacetimeNewSessionInput {
  package static let input = RouteInput(
    Self.self, body: .none("Starts a FaceTime session. Nothing to configure."), [])
}

/// `POST facetime/answer/:call_uuid`.
package enum FacetimeAnswerInput {
  package static let input = RouteInput(
    Self.self, body: .none("The call is `:call_uuid` in the path."), [])
}

/// `POST facetime/leave/:call_uuid`.
package enum FacetimeLeaveInput {
  package static let input = RouteInput(
    Self.self, body: .none("The call is `:call_uuid` in the path. Answers 201, not 200."), [])
}

// MARK: - Links and calls

/// `POST facetime/link`.
package enum FacetimeGenerateLinkInput {
  package static let addresses = InputField.strings("addresses")
    .described("People to pre-invite onto the link. The link is created either way.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Mints a FaceTime link that anyone holding it can join.",
      example: .obj([("addresses", .array([.string("+15551234567")]))]),
      required: false),
    [addresses])
}

/// `DELETE facetime/link`. No `urls` at all means every link this server minted.
package enum FacetimeInvalidateLinksInput {
  package static let urls = InputField.strings("urls")
    .described("The links to invalidate. Omit the field entirely to invalidate all of them.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Invalidates links this server minted.",
      example: .obj([("urls", .array([.string("https://facetime.apple.com/join#v=1&p=…")]))]),
      required: false),
    [urls])
}

/// `POST facetime/leave`.
///
/// The call arrives as `callUUID` or as `call_uuid`, and `callUUID` is read first. Both are
/// declared, because both are documented.
package enum FacetimeLeaveCallInput {
  package static let callUUID = InputField.string("callUUID")
    .described("The call to leave.")
    .required()
  // swift-format-ignore: AlwaysUseLowerCamelCase
  package static let call_uuid = InputField.string("call_uuid")
    .described(
      "The same thing under the name the reference server's clients send. Either is "
        + "accepted; send one.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Hangs up this Mac's side of a call.",
      example: .obj([("callUUID", .string("9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13"))])),
    [callUUID, call_uuid])
}

/// `POST facetime/call`. `addresses` is read first, then `address`.
package enum FacetimeCallInput {
  package static let addresses = InputField.strings("addresses")
    .described("Everyone to ring. Use this for a group call.")
    .required()
  package static let address = InputField.string("address")
    .described("A single callee, accepted in place of `addresses`.")
  package static let video = InputField.boolean("video")
    .described("Ring as FaceTime Video. Defaults to true; false rings as FaceTime Audio.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Places a FaceTime call and hands back a join link for it.",
      example: .obj([
        ("addresses", .array([.string("+15551234567")])), ("video", .bool(true)),
      ])),
    [addresses, address, video])
}

/// `POST facetime/:group_uuid/admit`.
package enum FacetimeAdmitInput {
  package static let address = InputField.string("address")
    .described("The knocker's handle, as reported by the members route.")
    .required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Admits someone knocking at a call. The call is `:group_uuid` in the path.",
      example: .obj([("address", .string("+15551234567"))])),
    [address])
}

/// `POST facetime/handoff/:call_uuid`.
package enum FacetimeHandoffInput {
  package static let input = RouteInput(
    Self.self, body: .none("The call is `:call_uuid` in the path."), [])
}

// MARK: - The call log

/// `GET facetime/recents`, paged with this route's own ceiling of 500.
package enum FacetimeRecentsInput {
  package static let service = InputField.string("service", in: .query)
    .described(
      "Which call log to read. Anything other than `all` returns FaceTime calls only.",
      allowed: ["facetime", "all"], default: "facetime")
  package static let limit = InputField.integer("limit", .parseInt, in: .query)
    .described("Maximum calls to return, 1 to 500.", default: "50")
  package static let offset = PagingInput.offset

  package static let input = RouteInput(Self.self, [service, limit, offset])
}

// MARK: - Commands

/// `POST facetime/cleanup`.
package enum FacetimeCleanupInput {
  package static let input = RouteInput(
    Self.self, body: .none("Means `clear everything this server minted, now`."), [])
}

/// `POST facetime/restart`.
package enum FacetimeRestartInput {
  package static let input = RouteInput(
    Self.self, body: .none("Restarts FaceTime.app. Nothing to configure."), [])
}

/// `POST facetime/dismiss-alert`, in a development build only.
package enum FacetimeDismissAlertInput {
  package static let input = RouteInput(
    Self.self, body: .none("Dismisses whatever alert FaceTime.app is showing."), [])
}
