//  FaceTimeResponses
//  What the v2 FaceTime routes answer with: links, calls, the people in a conversation, the
//  call log, and what a cleanup, a restart or a diagnostic did.
//
//  A link and a call each LEAVE OUT what they do not have (`group_uuid`, `name`,
//  `expiration`; `address`, `group_uuid`) rather than sending `null`: a link minted before a
//  conversation formed has no group, and a group call has no single peer. That is the shape
//  every FaceTime route has sent, so the fields are `@OmittedWhenNil` and the document lists
//  them as not required.

/// A FaceTime join link.
package struct FaceTimeLinkResponse: ResponseShape {
  package let url: String
  @OmittedWhenNil package var groupUUID: String?
  @OmittedWhenNil package var name: String?
  /// Epoch MILLISECONDS.
  @OmittedWhenNil package var expiration: Int?

  package init(url: String, groupUUID: String?, name: String?, expiration: Int?) {
    self.url = url
    self.groupUUID = groupUUID
    self.name = name
    self.expiration = expiration
  }

  package static let example = Self(
    url: "https://facetime.apple.com/join#v=1&p=…",
    groupUUID: "9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13", name: "Standup",
    expiration: 1_788_396_119_500)

  package static let fieldDescriptions = [
    "url": "The join link.",
    "group_uuid": "The conversation the link belongs to. Absent until one has formed.",
    "name": "The link's name. Absent when it has none.",
    "expiration": "When the link expires, epoch MILLISECONDS. Absent when it does not.",
  ]
}

/// A live FaceTime call.
package struct FaceTimeCallResponse: ResponseShape {
  package let callUUID: String
  package let status: String
  package let isVideo: Bool
  @OmittedWhenNil package var address: String?
  @OmittedWhenNil package var groupUUID: String?

  package init(
    callUUID: String, status: String, isVideo: Bool, address: String?, groupUUID: String?
  ) {
    self.callUUID = callUUID
    self.status = status
    self.isVideo = isVideo
    self.address = address
    self.groupUUID = groupUUID
  }

  package static let example = Self(
    callUUID: "2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22", status: "outgoing", isVideo: true,
    address: "+12025550143", groupUUID: "9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13")

  package static let fieldDescriptions = [
    "call_uuid": "Pass this to leave the call.",
    "status": "e.g. `outgoing`, `connected`.",
    "is_video": "False when it rings as FaceTime Audio.",
    "address": "The callee, for a one-to-one call. Absent for a group call.",
    "group_uuid": "The conversation, once one has formed. Absent before.",
  ]
}

/// What `facetime/call` answers with: the call that is now ringing, and the link.
package struct FaceTimePlacedCallResponse: ResponseShape {
  package let link: FaceTimeLinkResponse
  package let call: FaceTimeCallResponse

  package init(link: FaceTimeLinkResponse, call: FaceTimeCallResponse) {
    self.link = link
    self.call = call
  }

  package static let example = Self(
    link: FaceTimeLinkResponse.example, call: FaceTimeCallResponse.example)

  package static let fieldDescriptions = [
    "link": "The join link minted for this call.",
    "call": "The live call.",
  ]
}

/// What `facetime/handoff/:call_uuid` answers with: the link, in the shape the inherited
/// FaceTime routes use, where `link` is the URL as a STRING and the link's own fields ride
/// beside it.
package struct FaceTimeHandoffResponse: ResponseShape {
  package let link: String
  package let url: String
  @OmittedWhenNil package var groupUUID: String?
  @OmittedWhenNil package var name: String?
  @OmittedWhenNil package var expiration: Int?

  package init(_ link: FaceTimeLinkResponse) {
    self.link = link.url
    self.url = link.url
    self.groupUUID = link.groupUUID
    self.name = link.name
    self.expiration = link.expiration
  }

  package static let example = Self(FaceTimeLinkResponse.example)

  package static let fieldDescriptions = [
    "link": "The join link. Same value as `url`.",
    "url": "The join link.",
    "group_uuid": "The conversation the link belongs to. Absent until one has formed.",
    "name": "The link's name. Absent when it has none.",
    "expiration": "When the link expires, epoch MILLISECONDS. Absent when it does not.",
  ]
}

/// What `facetime/:group_uuid/admit` answers with.
package struct FaceTimeAdmittedResponse: ResponseShape {
  /// Always true: a refusal is an error response, not a `false` here. Stated rather than
  /// omitted so a client has something positive to branch on.
  package let admitted: Bool
  package let address: String

  package init(address: String) {
    self.admitted = true
    self.address = address
  }

  package static let example = Self(address: "+12025550143")

  package static let fieldDescriptions = [
    "admitted": "Always true; a failure is an error response.",
    "address": "The handle that was admitted.",
  ]
}

extension ResponseDeclaration {
  /// What `POST facetime/call` answers with.
  package static let facetimeCall = Self.object(
    FaceTimePlacedCallResponse.self,
    summary:
      "The call that is now ringing, and a link anyone can join it with. The call is placed "
      + "FIRST: if the link cannot be minted the call is still up, and the error carries the "
      + "call so it can be ended deliberately.")

  /// What `POST facetime/handoff/:call_uuid` answers with.
  package static let facetimeHandoff = Self.object(
    FaceTimeHandoffResponse.self,
    summary:
      "The link for a call this Mac just ANSWERED on your behalf. Returned immediately; "
      + "admitting joiners and dropping the Mac happen in the background, and the Mac only "
      + "leaves once somebody has actually joined.")

  /// What `POST facetime/:group_uuid/admit` answers with.
  package static let facetimeAdmit = Self.object(
    FaceTimeAdmittedResponse.self, summary: "Confirmation that the knocker was let in.")

  /// What `POST facetime/link` answers with.
  package static let facetimeGenerateLink = Self.object(
    FaceTimeGeneratedLinkResponse.self,
    summary:
      "A new FaceTime link, with the addresses in the request already invited onto it. "
      + "Remembered as this server's, so a cleanup can invalidate it later.")

  /// What `DELETE facetime/link` answers with.
  package static let facetimeInvalidateLinks = Self.object(
    FaceTimeInvalidatedResponse.self,
    summary:
      "The links invalidated: the ones named in `urls`, or with no body every link this "
      + "server minted. Never a link the person created by hand.")

  /// What `POST facetime/leave` answers with.
  package static let facetimeLeaveCall = Self.object(
    FaceTimeLeftResponse.self, summary: "That this Mac left the call.")

  /// What `GET facetime/:group_uuid/members` answers with.
  package static let facetimeMembers = Self.list(
    FaceTimeMemberResponse.self,
    summary: "Everyone on the conversation's roster: who is in the call, and who is knocking.")

  /// What `GET facetime/recents` answers with.
  package static let facetimeRecents = Self.list(
    FaceTimeCallRecordResponse.self,
    summary:
      "Recent calls from the macOS call log, newest first. Needs no helper: FaceTime writes "
      + "the log whether or not it is injected. `?service=all` includes phone calls.")

  /// What `POST facetime/cleanup` answers with.
  package static let facetimeCleanup = Self.object(
    FaceTimeCleanupResponse.self,
    summary:
      "What the cleanup cleared: links this server minted, calls this Mac was stuck in, and "
      + "FaceTime alerts dismissed.")

  /// What `POST facetime/restart` answers with.
  package static let facetimeRestart = Self.object(
    FaceTimeRestartingResponse.self,
    summary:
      "That FaceTime is restarting, with its Private API helper injected again. Answered "
      + "before the restart begins.")

  /// What `GET facetime/:group_uuid/debug` answers with, in a development build only.
  package static let facetimeDebug = Self.object(
    FaceTimeDebugResponse.self,
    summary:
      "A conversation's raw `TUConversation` state, each property as the string FaceTime "
      + "describes it with. For diagnosing FaceTime itself: the keys are FaceTime's and "
      + "change with it. Development builds only.")

  /// What `GET facetime/windows` answers with, in a development build only.
  package static let facetimeWindows = Self.object(
    FaceTimeWindowsResponse.self,
    summary: "The titles of FaceTime's open windows. Development builds only.")

  /// What `POST facetime/dismiss-alert` answers with, in a development build only.
  package static let facetimeDismissAlert = Self.object(
    FaceTimeDismissedResponse.self,
    summary: "How many FaceTime alerts were dismissed. Development builds only.")
}

/// What `facetime/link` answers with: the new link, under `link`.
package struct FaceTimeGeneratedLinkResponse: ResponseShape {
  package let link: FaceTimeLinkResponse

  package init(link: FaceTimeLinkResponse) { self.link = link }

  package static let example = Self(link: FaceTimeLinkResponse.example)

  package static let fieldDescriptions = ["link": "The new link."]
}

/// What invalidating links did.
package struct FaceTimeInvalidatedResponse: ResponseShape {
  package let invalidated: [String]
  package let count: Int

  package init(invalidated: [String]) {
    self.invalidated = invalidated
    self.count = invalidated.count
  }

  package static let example = Self(invalidated: ["https://facetime.apple.com/join#v=1&p=…"])

  package static let fieldDescriptions = [
    "invalidated": "The URLs of the links that no longer work.",
    "count": "How many there are.",
  ]
}

/// That this Mac left a call.
package struct FaceTimeLeftResponse: ResponseShape {
  package let left: Bool
  package let callUUID: String

  package init(callUUID: String) {
    self.left = true
    self.callUUID = callUUID
  }

  package static let example = Self(callUUID: "2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22")

  package static let fieldDescriptions = [
    "left": "Always true; a failure is an error response.",
    "call_uuid": "The call this Mac left.",
  ]
}

/// One person on a conversation's roster.
package struct FaceTimeMemberResponse: ResponseShape {
  package let address: String
  package let isActive: Bool
  package let isLightweight: Bool
  package let isPending: Bool
  package let isWaitingToBeLetIn: Bool
  package let joinedFromLetMeIn: Bool
  @OmittedWhenNil package var displayName: String?
  @OmittedWhenNil package var nickname: String?

  package init(
    address: String, isActive: Bool, isLightweight: Bool, isPending: Bool,
    isWaitingToBeLetIn: Bool, joinedFromLetMeIn: Bool, displayName: String?, nickname: String?
  ) {
    self.address = address
    self.isActive = isActive
    self.isLightweight = isLightweight
    self.isPending = isPending
    self.isWaitingToBeLetIn = isWaitingToBeLetIn
    self.joinedFromLetMeIn = joinedFromLetMeIn
    self.displayName = displayName
    self.nickname = nickname
  }

  package static let example = Self(
    address: "+12025550143", isActive: false, isLightweight: false, isPending: true,
    isWaitingToBeLetIn: true, joinedFromLetMeIn: true, displayName: "BB Test",
    nickname: "Guest")

  package static let fieldDescriptions = [
    "address": "Their FaceTime address, or a `temp:` handle for someone who joined by link.",
    "is_active": "Whether they are actually in the call: the authority on presence.",
    "is_lightweight": "Whether they are a guest with no FaceTime address.",
    "is_pending": "Whether they are on the roster and not in the call.",
    "is_waiting_to_be_let_in": "Whether they are knocking: the ones `admit` is for.",
    "joined_from_let_me_in":
      "Whether they arrived by a let-me-in request. Not proof of admission: a guest reads "
      + "true from the moment it knocks.",
    "display_name": "FaceTime's display name for them. Absent when it resolved none.",
    "nickname": "The name a link guest typed. Absent for anyone else.",
  ]
}

/// One person a logged call was with.
package struct FaceTimeParticipantResponse: ResponseShape {
  package let address: String

  package init(address: String) { self.address = address }

  package static let example = Self(address: "+12025550143")

  package static let fieldDescriptions = ["address": "Their address, as the call log has it."]
}

/// One entry of the call log.
package struct FaceTimeCallRecordResponse: ResponseShape {
  package let callUUID: String
  package let dateCreated: Int
  package let duration: Int
  package let isOutgoing: Bool
  package let isAnswered: Bool
  package let isMissed: Bool
  package let isVideo: Bool
  package let participants: [FaceTimeParticipantResponse]
  @OmittedWhenNil package var address: String?
  @OmittedWhenNil package var displayName: String?
  @OmittedWhenNil package var service: String?
  @OmittedWhenNil package var groupUUID: String?

  package init(
    callUUID: String, dateCreated: Int, duration: Int, isOutgoing: Bool, isAnswered: Bool,
    isMissed: Bool, isVideo: Bool, participants: [FaceTimeParticipantResponse],
    address: String?, displayName: String?, service: String?, groupUUID: String?
  ) {
    self.callUUID = callUUID
    self.dateCreated = dateCreated
    self.duration = duration
    self.isOutgoing = isOutgoing
    self.isAnswered = isAnswered
    self.isMissed = isMissed
    self.isVideo = isVideo
    self.participants = participants
    self.address = address
    self.displayName = displayName
    self.service = service
    self.groupUUID = groupUUID
  }

  package static let example = Self(
    callUUID: "2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22", dateCreated: 1_788_396_119_000,
    duration: 61_250, isOutgoing: false, isAnswered: true, isMissed: false, isVideo: true,
    participants: [FaceTimeParticipantResponse.example], address: "+12025550143",
    displayName: "BB Test", service: "FaceTime", groupUUID: "9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13")

  package static let fieldDescriptions = [
    "call_uuid": "The call's UUID: the one a live call reports as `call_uuid`.",
    "date_created": "When the call began, in epoch milliseconds.",
    "duration": "How long it lasted, in MILLISECONDS, like every other time here.",
    "is_outgoing": "Whether this Mac's account placed it.",
    "is_answered": "Whether it was answered.",
    "is_missed": "An incoming call nobody answered. An unanswered outgoing call is not missed.",
    "is_video": "Whether it was a video call.",
    "participants": "Everyone it was with.",
    "address": "The other party, for a one-to-one call. Absent when the log has none.",
    "display_name": "The name the call log has for them. Absent when it has none.",
    "service":
      "`FaceTime` or `Phone`, or the provider's own identifier for one this server does not "
      + "know. Absent when the log does not say.",
    "group_uuid": "The FaceTime conversation, for a group call. Absent otherwise.",
  ]
}

/// What a FaceTime cleanup cleared.
package struct FaceTimeCleanupResponse: ResponseShape {
  package let invalidatedLinks: [String]
  package let leftCalls: [String]
  package let dismissedAlerts: Int
  package let count: Int
  @OmittedWhenNil package var failure: String?

  package init(
    invalidatedLinks: [String], leftCalls: [String], dismissedAlerts: Int, failure: String?
  ) {
    self.invalidatedLinks = invalidatedLinks
    self.leftCalls = leftCalls
    self.dismissedAlerts = dismissedAlerts
    self.count = invalidatedLinks.count + leftCalls.count
    self.failure = failure
  }

  package static let example = Self(
    invalidatedLinks: ["https://facetime.apple.com/join#v=1&p=…"],
    leftCalls: ["2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22"], dismissedAlerts: 1,
    failure: "FaceTime did not answer")

  package static let fieldDescriptions = [
    "invalidated_links": "The links this server minted that no longer work.",
    "left_calls": "The calls this Mac left.",
    "dismissed_alerts": "How many FaceTime alerts were dismissed.",
    "count": "Links invalidated plus calls left.",
    "failure":
      "Why the cleanup could not run, for a person. Absent when it ran: an empty result is "
      + "otherwise indistinguishable from nothing to clean up.",
  ]
}

/// That FaceTime is restarting.
package struct FaceTimeRestartingResponse: ResponseShape {
  package let restarting: Bool

  package init() { self.restarting = true }

  package static let example = Self()

  package static let fieldDescriptions = [
    "restarting": "Always true: the restart is scheduled to follow this answer."
  ]
}

/// A conversation's raw state: FaceTime's own property names, each described as a string.
package struct FaceTimeDebugResponse: ResponseShape {
  package let state: ResponseMap<String>

  package init(_ state: [String: String]) { self.state = ResponseMap(state) }

  /// The map IS the answer, with no key of its own around it.
  package func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(state)
  }

  package static let example = Self(["state": "2", "letMeInRequestState": "0"])

  package static let fieldDescriptions: [String: String] = [:]
}

/// FaceTime's open windows.
package struct FaceTimeWindowsResponse: ResponseShape {
  package let windows: [String]

  package init(windows: [String]) { self.windows = windows }

  package static let example = Self(windows: ["FaceTime"])

  package static let fieldDescriptions = ["windows": "Each open window's title."]
}

/// What dismissing FaceTime's alerts did.
package struct FaceTimeDismissedResponse: ResponseShape {
  package let dismissed: Int
  package let wasBlocked: Bool

  package init(dismissed: Int) {
    self.dismissed = dismissed
    self.wasBlocked = dismissed > 0
  }

  package static let example = Self(dismissed: 1)

  package static let fieldDescriptions = [
    "dismissed": "How many alerts were dismissed.",
    "was_blocked": "Whether an alert was in the way: true whenever one was dismissed.",
  ]
}
