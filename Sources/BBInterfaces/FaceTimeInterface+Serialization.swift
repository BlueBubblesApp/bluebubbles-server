//  FaceTimeInterface+Serialization
//  The FaceTime routes' wire shapes, projected from the typed values `FaceTimeInterface`
//  returns.
//
//  Here rather than in the handlers so the app and a test reach the same projection the routes
//  send, and so the handler stays parse, call, serialize. The inherited routes and the
//  additive ones use DIFFERENT shapes for a link; `serialize(v1:)` says why.
//
//  Every v2 route answers with a `ResponseShape` from `FaceTimeResponses`, built here. The
//  inherited v1 routes keep their `JSONValue` projection, which `V2ResponsePinTests` holds to
//  the hand-off shape.

import BBCore
import BBFaceTime
import BBPrivateAPIContract
import BBRouteContract
import BBSystem
import Foundation

extension FaceTimeInterface {

  /// The inherited routes' shape, which is NOT the same as the additive routes'.
  ///
  /// Node answers `session` and `answer` with `data.link`: a bare URL STRING:
  ///
  ///     new Success(ctx, { data: { link } })      // link is session.url
  ///
  /// Answering with `data.url` instead gives an existing client reading `data.link`
  /// `undefined` on the two routes it already depends on.
  ///
  /// `link` is the compatibility contract; `url`/`group_uuid` ride along because extra keys
  /// are harmless to a client that ignores them, and the group UUID is what a client needs
  /// to admit joiners. A field the link lacks is left out, as on every FaceTime route.
  package static func serialize(v1 link: FaceTimeLink) -> JSONValue {
    var fields: [String: JSONValue] = ["link": .string(link.url), "url": .string(link.url)]
    if let group = link.groupUUID { fields["group_uuid"] = .string(group) }
    if let name = link.name { fields["name"] = .string(name) }
    if let expires = link.expiresAt {
      fields["expiration"] = .int(Int(expires.epochMilliseconds(rounded: .toNearestOrAwayFromZero)))
    }
    return .object(fields)
  }

  /// What `facetime/handoff/:call_uuid` answers with: `serialize(v1:)`'s shape, as a type.
  package static func serialize(handoff link: FaceTimeLink) -> FaceTimeHandoffResponse {
    FaceTimeHandoffResponse(serialize(link))
  }

  /// What `facetime/call` answers with: the call that is now ringing, and the link.
  package static func serialize(placed call: FaceTimeCall, link: FaceTimeLink)
    -> FaceTimePlacedCallResponse
  {
    FaceTimePlacedCallResponse(link: serialize(link), call: serialize(call))
  }

  /// A link, as every v2 FaceTime route reports one.
  package static func serialize(_ link: FaceTimeLink) -> FaceTimeLinkResponse {
    FaceTimeLinkResponse(
      url: link.url, groupUUID: link.groupUUID, name: link.name,
      expiration: link.expiresAt.map {
        Int($0.epochMilliseconds(rounded: .toNearestOrAwayFromZero))
      })
  }

  /// A live call: the success shape of `facetime/call`, and what its error carries when the
  /// call could mint no link.
  package static func serialize(_ call: FaceTimeCall) -> FaceTimeCallResponse {
    FaceTimeCallResponse(
      callUUID: call.callUUID, status: call.status.name, isVideo: call.isVideo,
      address: call.handle?.value, groupUUID: call.groupUUID)
  }

  /// One call-log entry, in the shape the rest of the FaceTime API uses.
  ///
  /// The database's vocabulary is NOT the wire's, and the mapping is deliberate:
  ///
  ///   - `ZUNIQUE_ID` is the call's UUID (the same value `TUCall.callUUID` reports) so it
  ///     goes out as `call_uuid`, matching a live call. A client can correlate a recents
  ///     entry with a live call it already holds.
  ///   - `ZSERVICE_PROVIDER` is a bundle id (`com.apple.FaceTime`). Everywhere else in this
  ///     API `service` is a NAME a client displays ("iMessage", "SMS") so it is mapped to
  ///     "FaceTime"/"Phone" rather than leaking Apple's identifier.
  ///   - `participants` are handle OBJECTS, because `chat.participants` are, and a client
  ///     that already renders those should not need a second code path for bare strings.
  ///   - Times are milliseconds, like every other time value the API returns. `duration`
  ///     included, so `date_created + duration` is meaningful rather than a unit trap.
  ///
  /// `is_missed` is derived rather than stored: the log records direction and answer
  /// separately, and an unanswered OUTGOING call is not a missed call.
  package static func serialize(_ call: CallRecord) -> FaceTimeCallRecordResponse {
    FaceTimeCallRecordResponse(
      callUUID: call.id,
      dateCreated: Int(call.date.epochMilliseconds(rounded: .toNearestOrAwayFromZero)),
      duration: Int((call.duration * 1000).rounded()),
      isOutgoing: call.isOutgoing, isAnswered: call.isAnswered, isMissed: call.isMissed,
      isVideo: call.isVideo,
      participants: call.participants.map(FaceTimeParticipantResponse.init(address:)),
      address: call.address, displayName: call.displayName,
      service: call.service.map(serviceName), groupUUID: call.groupUUID)
  }

  /// The provider bundle id, as a name a client can show.
  ///
  /// Falls through to the raw value rather than guessing: a provider we have not seen is
  /// better reported verbatim than flattened into "Phone" and quietly mislabeled.
  package static func serviceName(_ provider: String) -> String {
    switch provider {
    case "com.apple.FaceTime": "FaceTime"
    case "com.apple.Telephony", "com.apple.telephony": "Phone"
    default: provider
    }
  }

  /// One person on a conversation's roster. `is_active` is the authority on presence:
  /// roster membership is not presence (see `FaceTimeMember.isActive`). `is_pending` alone
  /// cannot distinguish "never knocked" from "knocked and was admitted", which is what the
  /// hand-off decision rests on, so both are surfaced.
  package static func serialize(_ member: FaceTimeMember) -> FaceTimeMemberResponse {
    FaceTimeMemberResponse(
      address: member.handle.value, isActive: member.isActive,
      isLightweight: member.isLightweight, isPending: member.isPending,
      isWaitingToBeLetIn: member.isWaitingToBeLetIn,
      joinedFromLetMeIn: member.joinedFromLetMeIn, displayName: member.handle.displayName,
      nickname: member.nickname)
  }

  /// What `facetime/cleanup` answers with.
  ///
  /// `failure` is surfaced rather than swallowed: an empty result is otherwise
  /// indistinguishable from "there was nothing to clean up".
  package static func serialize(_ result: FaceTimeCoordinator.CleanupResult)
    -> FaceTimeCleanupResponse
  {
    FaceTimeCleanupResponse(
      invalidatedLinks: result.links, leftCalls: result.calls, dismissedAlerts: result.alerts,
      failure: result.failure)
  }
}
