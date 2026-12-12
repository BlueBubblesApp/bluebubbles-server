//  V2RouteResponsePinTests
//  The exact `data` tree every v2 route converted to a `ResponseShape` sends, pinned as a
//  literal captured from the hand-built `JSONValue` projection it replaced.
//
//  The move from a `JSONValue.object([…])` literal to a type had to change no byte a client
//  reads. Each pin below is the tree the OLD projection produced for the same synthetic value
//  (`V2RoutePinFixtures`), rendered by `V2ResponsePinTests.render`, which tells `int` from
//  `double` and `null` from an absent key. Each value is driven with every optional present
//  and with every optional absent, because the routes differ in what "absent" means: the
//  security records, a FaceTime member and a Find My location LEAVE THE KEY OUT, the alert,
//  the poll and the mute state send `null`. A shape that got one of those backwards fails
//  here, where a check of the document alone would pass it.
//
//  Synthetic values only (`TestDataPolicyTests`).

import BBAuth
import BBCore
import BBInterfaces
import BBPrivateAPIContract
import BBRouteContract
import Foundation
import Testing

@Suite("Every converted v2 route sends what it sent before")
struct V2RouteResponsePinTests {
  typealias F = V2RoutePinFixtures

  /// `render`, with a newline written as `\n` so a pin stays on one line.
  private func pin(
    _ shape: any ResponseShape, _ expected: String,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let rendered = V2ResponsePinTests.render(shape.json).replacingOccurrences(
      of: "\n", with: "\\n")
    #expect(rendered == expected, sourceLocation: sourceLocation)
  }

  @Test("GET server/security/blocklist, allowlist and failures; POST allowlist")
  func security() throws {
    pin(
      AccessControlService.serialize(try F.blocked(complete: true)),
      #"{address: "203.0.113.7", blocked_at: int(1788396181000), expires_at: int(1788399781000), failure_count: int(12), first_seen_at: int(1788396119000), id: "7068752C-7344-5988-9859-FDA2771005FA", is_permanent: bool(false), last_seen_at: int(1788396180000), reason: "repeated authentication failures"}"#
    )
    pin(
      AccessControlService.serialize(try F.blocked(complete: false)),
      #"{address: "203.0.113.7", blocked_at: int(1788396181000), failure_count: int(12), first_seen_at: int(1788396119000), id: "7068752C-7344-5988-9859-FDA2771005FA", is_permanent: bool(true), last_seen_at: int(1788396180000), reason: "repeated authentication failures"}"#
    )
    pin(
      AccessControlService.serialize(F.allowed(complete: true)),
      #"{cidr: "198.51.100.0/24", created_at: int(1788396119000), id: "27CB5998-EFFD-5428-88E0-8A0360C9F984", note: "office"}"#
    )
    pin(
      AccessControlService.serialize(F.allowed(complete: false)),
      #"{cidr: "198.51.100.0/24", created_at: int(1788396119000), id: "27CB5998-EFFD-5428-88E0-8A0360C9F984"}"#
    )
    pin(
      AccessControlService.serialize(try F.failure(complete: true)),
      #"{address: "203.0.113.7", at: int(1788396119000), id: "6F1D2C3B-4A59-4E68-9D7C-1B2A3F4E5D60", path: "/api/v1/ping", reason: "wrong password"}"#
    )
    pin(
      AccessControlService.serialize(try F.failure(complete: false)),
      #"{at: int(1788396119000), id: "6F1D2C3B-4A59-4E68-9D7C-1B2A3F4E5D60", path: "/api/v1/ping", reason: "wrong password"}"#
    )
  }

  @Test("GET /api/v2/server/alert, GET server/subscription, PUT /api/v2/webhook/:id")
  func server() throws {
    pin(
      AdminInterface.serialize(F.alert(complete: true)),
      #"{actions: ["open-logs", "relaunch"], body: "BB test body", created: "2026-09-03T00:41:59.000Z", dedupeKey: "bb.test", diagnostics: "code: E1\ncontext:\n  port: 1234", id: int(42), isRead: bool(true), lastOccurredAt: "2026-09-03T01:41:59.000Z", occurrenceCount: int(3), readAt: "2026-09-03T01:41:59.000Z", severity: "warning", source: "AccessControl", title: "BB test title", updated: "2026-09-03T01:41:59.000Z"}"#
    )
    pin(
      AdminInterface.serialize(F.alert(complete: false)),
      #"{actions: [], body: "BB test body", created: "2026-09-03T00:41:59.000Z", dedupeKey: null, diagnostics: null, id: int(42), isRead: bool(false), lastOccurredAt: "2026-09-03T00:41:59.000Z", occurrenceCount: int(1), readAt: null, severity: "warning", source: "AccessControl", title: "BB test title", updated: "2026-09-03T00:41:59.000Z"}"#
    )
    pin(
      SubscriptionReport.serialize(F.subscription(complete: true)),
      #"{available_tiers: [{id: "pro", name: "Pro", purchase_url: "https://bluebubbles.app/pricing", rank: int(1)}], features: ["beta.feature"], is_perpetual: bool(false), refresh_failing_since: int(1788396119000), status: "unverifiable", subscription_ends_at: int(1788399719000), tier: "pro"}"#
    )
    pin(
      SubscriptionReport.serialize(F.subscription(complete: false)),
      #"{available_tiers: [{id: "pro", name: "Pro", purchase_url: "https://bluebubbles.app/pricing", rank: int(1)}], features: [], is_perpetual: bool(false), status: "none", tier: null}"#
    )
    pin(
      AdminInterface.serialize(F.webhook(complete: true)),
      #"{created: "2026-09-03T00:41:59.000Z", events: ["new-message", "updated-message"], followRedirects: bool(true), hasSigningSecret: bool(true), id: int(7), url: "https://example.com/hook"}"#
    )
    pin(
      AdminInterface.serialize(F.webhook(complete: false)),
      #"{created: "2026-09-03T00:41:59.000Z", events: [], followRedirects: bool(false), hasSigningSecret: bool(false), id: int(0), url: "https://example.com/hook"}"#
    )
  }

  @Test("GET message/app/:guid and GET message/poll/:guid")
  func messages() throws {
    pin(
      MessageReader.serialize(F.appMessage(0)),
      #"{app_id: null, app_name: null, balloon_bundle_id: null, caption: null, guid: "B0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", session_id: null, summary: null, url: null}"#
    )
    pin(
      MessageReader.serialize(F.appMessage(1)),
      #"{app_id: int(1234), app_name: "BB Test App", balloon_bundle_id: "com.apple.messages.MSMessageExtensionBalloonPlugin:X:Y", caption: "BB test", guid: "B0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", payload_json: {board: ["x", null], move: int(3)}, session_id: "5D1E2F30-4152-4637-8899-AABBCCDDEEFF", summary: "BB test summary", url: "data:,e30="}"#
    )
    pin(
      MessageReader.serialize(F.appMessage(2)),
      #"{app_id: int(1234), app_name: "BB Test App", balloon_bundle_id: "com.apple.messages.MSMessageExtensionBalloonPlugin:X:Y", caption: "BB test", guid: "B0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", payload_fields: [{name: "a", value: "1"}, {name: "b", value: "2"}], session_id: "5D1E2F30-4152-4637-8899-AABBCCDDEEFF", summary: "BB test summary", url: "data:,e30="}"#
    )
    pin(
      MessageReader.serialize(F.appMessage(3)),
      #"{app_id: int(1234), app_name: "BB Test App", balloon_bundle_id: "com.apple.messages.MSMessageExtensionBalloonPlugin:X:Y", caption: "BB test", game_pigeon: {fields: [{name: "game", value: "8ball"}, {name: "id", value: "G1"}], game: "8ball", game_id: "G1", version: int(52)}, guid: "B0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", session_id: "5D1E2F30-4152-4637-8899-AABBCCDDEEFF", summary: "BB test summary", url: "data:,e30="}"#
    )
    pin(
      PollInterface.serialize(F.poll(complete: true)),
      #"{creator_handle: "someone@example.com", guid: "C0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", latest_state_guid: "E0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", options: [{can_be_edited: bool(true), creator_handle: "someone@example.com", id: "O1", text: "One"}], session_id: "5D1E2F30-4152-4637-8899-AABBCCDDEEFF", title: "BB test poll", votes: [{date: int(1788396119000), guid: "D0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", handle: "someone@example.com", option_ids: ["O1"]}]}"#
    )
    pin(
      PollInterface.serialize(F.poll(complete: false)),
      #"{creator_handle: null, guid: "C0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", latest_state_guid: "E0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", options: [{can_be_edited: bool(true), creator_handle: null, id: "O1", text: "One"}], session_id: null, title: "BB test poll", votes: [{date: null, guid: "D0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", handle: null, option_ids: ["O1"]}]}"#
    )
  }

  @Test("The chat mute, filter, spam, history and background routes")
  func chats() throws {
    pin(
      ChatInterface.serialize(F.mute(complete: true)),
      #"{is_indefinite: bool(false), is_muted: bool(true), muted_until: int(1788399719000)}"#)
    pin(
      ChatInterface.serialize(F.mute(complete: false)),
      #"{is_indefinite: bool(false), is_muted: bool(false), muted_until: null}"#)
    pin(
      ChatInterface.serialize(F.filter(complete: true)),
      #"{can_report_junk: bool(true), filter_category: int(3), is_filtered: int(2), is_in_unknown_senders_filter: bool(false), is_known_sender: bool(true), was_detected_as_sms_spam: bool(false)}"#
    )
    pin(
      ChatInterface.serialize(F.filter(complete: false)),
      #"{can_report_junk: bool(false), is_filtered: int(0), is_in_unknown_senders_filter: bool(true), is_known_sender: bool(false), was_detected_as_sms_spam: bool(false)}"#
    )
    pin(
      ChatInterface.serialize(F.spam(complete: true)),
      #"{dry_run: bool(false), filter: {can_report_junk: bool(true), filter_category: int(3), is_filtered: int(2), is_in_unknown_senders_filter: bool(false), is_known_sender: bool(true), was_detected_as_sms_spam: bool(false)}, message_count: int(4), reported_to_carrier: bool(true)}"#
    )
    pin(
      ChatInterface.serialize(F.spam(complete: false)),
      #"{dry_run: bool(true), filter: {can_report_junk: bool(false), is_filtered: int(0), is_in_unknown_senders_filter: bool(true), is_known_sender: bool(false), was_detected_as_sms_spam: bool(false)}, message_count: int(0), reported_to_carrier: bool(false)}"#
    )
    pin(
      ChatClearedResponse(deleted: true),
      #"{deleted: bool(true)}"#)
    pin(
      ChatClearedResponse(deleted: false),
      #"{deleted: bool(false)}"#)
    pin(
      ChatInterface.serialize(F.background(0)),
      #"{available: bool(true), byte_size: int(3), content_type: "image/heic", extension_identifier: "com.example.backgrounds", identifier: "BG1", is_high_key: bool(true), luminance: double(0.25)}"#
    )
    pin(
      ChatInterface.serialize(F.background(1)),
      #"{available: bool(true), byte_size: int(3), content_type: "image/heic", extension_identifier: null, identifier: "BG1", is_high_key: null, luminance: null}"#
    )
    pin(
      ChatInterface.serialize(F.background(2)),
      #"{available: bool(false), identifier: null}"#)
    pin(
      ChatInterface.serialize(F.background(3)),
      #"{available: bool(false), identifier: "BG1"}"#)
    pin(
      ChatInterface.serialize(F.backgroundFetch(complete: true)),
      #"{available: bool(true), identifier: "BG1", requested: bool(true)}"#)
    pin(
      ChatInterface.serialize(F.backgroundFetch(complete: false)),
      #"{available: bool(false), identifier: null, requested: bool(true)}"#)
  }

  @Test("The Find My status, refresh, request and sharing routes")
  func findMy() throws {
    pin(
      FindMyInterface.serialize(F.findMyStatus(complete: true), features: F.features),
      #"{active_device: {is_this_device: bool(true), name: "BB Mac"}, available: bool(true), backend: "findmy-locate", features: {findmy_enhanced: {enabled: bool(true), reason: "Adds Find My status, per-person location refresh, and location-share requests. Off by default because it adds endpoints the previous server did not have, which a client can detect.", summary: "Enhanced Find My"}, findmy_location_sharing: {enabled: bool(false), reason: "Development only: the routes this would enable are not built into a release server. The location shared is THIS MAC's, not the location of the device that asked, and nothing can change it, so a phone asking to share its location would instead share wherever this Mac sits, indefinitely.", summary: "Find My location sharing"}}, provisioned: bool(true), restricted: bool(false), sharing_disabled: bool(false)}"#
    )
    pin(
      FindMyInterface.serialize(F.findMyStatus(complete: false), features: F.features),
      #"{active_device: null, available: bool(false), backend: "none", features: {findmy_enhanced: {enabled: bool(true), reason: "Adds Find My status, per-person location refresh, and location-share requests. Off by default because it adds endpoints the previous server did not have, which a client can detect.", summary: "Enhanced Find My"}, findmy_location_sharing: {enabled: bool(false), reason: "Development only: the routes this would enable are not built into a release server. The location shared is THIS MAC's, not the location of the device that asked, and nothing can change it, so a phone asking to share its location would instead share wherever this Mac sits, indefinitely.", summary: "Find My location sharing"}}, provisioned: bool(false), restricted: bool(false), sharing_disabled: bool(true)}"#
    )
    pin(
      FindMyInterface.serialize(F.friend(0)),
      #"{handle: "someone@example.com", is_following_my_location: bool(true), is_sharing_with_me: bool(true), location: {altitude: double(20.0), horizontal_accuracy: double(12.5), is_locating_in_progress: bool(true), label: "Work", last_updated: int(1788396119000), latitude: double(38.9), long_address: "Washington, DC", longitude: double(-77.03), short_address: "Washington", status: "live"}}"#
    )
    pin(
      FindMyInterface.serialize(F.friend(1)),
      #"{handle: "someone@example.com", is_following_my_location: bool(false), is_sharing_with_me: bool(true), location: {is_locating_in_progress: bool(false), status: "legacy"}}"#
    )
    pin(
      FindMyInterface.serialize(F.friend(2)),
      #"{handle: "someone@example.com", is_following_my_location: bool(false), is_sharing_with_me: bool(false), location: null}"#
    )
    pin(
      FindMyShareRequestedResponse(address: F.address),
      #"{address: "someone@example.com", requested: bool(true)}"#)
    pin(
      FindMySharingStartedResponse(duration: FindMyShareDuration.oneHour.rawValue),
      #"{duration: "one-hour", sharing: bool(true)}"#)
    pin(
      FindMySharingStoppedResponse(),
      #"{sharing: bool(false)}"#)
  }

  @Test("The FaceTime link, leave, roster, recents, cleanup, restart and diagnostic routes")
  func faceTime() throws {
    pin(
      FaceTimeGeneratedLinkResponse(link: FaceTimeInterface.serialize(F.link(complete: true))),
      #"{link: {expiration: int(1788399719000), group_uuid: "9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13", name: "BB test", url: "https://facetime.apple.com/join#v=1&p=AAAA"}}"#
    )
    pin(
      FaceTimeGeneratedLinkResponse(link: FaceTimeInterface.serialize(F.link(complete: false))),
      #"{link: {url: "https://facetime.apple.com/join#v=1&p=AAAA"}}"#)
    pin(
      FaceTimeInterface.serialize(F.member(complete: true)),
      #"{address: "someone@example.com", display_name: "BB Test", is_active: bool(true), is_lightweight: bool(false), is_pending: bool(false), is_waiting_to_be_let_in: bool(false), joined_from_let_me_in: bool(true), nickname: "Guest"}"#
    )
    pin(
      FaceTimeInterface.serialize(F.member(complete: false)),
      #"{address: "someone@example.com", is_active: bool(false), is_lightweight: bool(false), is_pending: bool(true), is_waiting_to_be_let_in: bool(true), joined_from_let_me_in: bool(false)}"#
    )
    pin(
      FaceTimeInterface.serialize(F.callRecord(complete: true)),
      #"{address: "someone@example.com", call_uuid: "2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22", date_created: int(1788396119000), display_name: "BB Test", duration: int(61250), group_uuid: "9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13", is_answered: bool(true), is_missed: bool(false), is_outgoing: bool(false), is_video: bool(true), participants: [{address: "someone@example.com"}], service: "FaceTime"}"#
    )
    pin(
      FaceTimeInterface.serialize(F.callRecord(complete: false)),
      #"{call_uuid: "2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22", date_created: int(1788396119000), duration: int(61250), is_answered: bool(false), is_missed: bool(false), is_outgoing: bool(true), is_video: bool(true), participants: []}"#
    )
    pin(
      FaceTimeInterface.serialize(F.cleanup(complete: true)),
      #"{count: int(2), dismissed_alerts: int(1), failure: "BB test failure", invalidated_links: ["https://facetime.apple.com/join#v=1&p=AAAA"], left_calls: ["2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22"]}"#
    )
    pin(
      FaceTimeInterface.serialize(F.cleanup(complete: false)),
      #"{count: int(0), dismissed_alerts: int(0), invalidated_links: [], left_calls: []}"#)
    pin(
      FaceTimeLeftResponse(callUUID: "2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22"),
      #"{call_uuid: "2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22", left: bool(true)}"#)
    pin(
      FaceTimeInvalidatedResponse(invalidated: ["https://facetime.apple.com/join#v=1&p=AAAA"]),
      #"{count: int(1), invalidated: ["https://facetime.apple.com/join#v=1&p=AAAA"]}"#)
    pin(
      FaceTimeInvalidatedResponse(invalidated: []),
      #"{count: int(0), invalidated: []}"#)
    pin(
      FaceTimeRestartingResponse(),
      #"{restarting: bool(true)}"#)
    pin(
      FaceTimeDebugResponse(["conversation": "<TUConversation 0x1>", "state": "2"]),
      #"{conversation: "<TUConversation 0x1>", state: "2"}"#)
    pin(
      FaceTimeWindowsResponse(windows: ["Window A"]),
      #"{windows: ["Window A"]}"#)
    pin(
      FaceTimeDismissedResponse(dismissed: 2),
      #"{dismissed: int(2), was_blocked: bool(true)}"#)
    pin(
      FaceTimeDismissedResponse(dismissed: 0),
      #"{dismissed: int(0), was_blocked: bool(false)}"#)
  }

  @Test("POST auth/register, auth/token and auth/rotate")
  func auth() throws {
    pin(
      TokenAuthService.serialize(F.credentials),
      #"{client_id: "client-1", client_secret: "secret-1"}"#)
    pin(
      TokenAuthService.serialize(F.grant),
      #"{access_token: "token-1", expires_in: int(3600), scope: "messages:read messages:write", token_type: "Bearer"}"#
    )
  }

  @Test("GET /api/v2/icloud/contact: a card with a photo, and one with nothing")
  func contactCard() throws {
    let avatar = FileManager.default.temporaryDirectory.appendingPathComponent(
      "bb-pin-avatar-\(UUID().uuidString)")
    try Data([0x42, 0x42]).write(to: avatar)
    defer { try? FileManager.default.removeItem(at: avatar) }
    pin(
      AccountInterface.serialize(F.contactCard(complete: true, avatarPath: avatar.path)),
      #"{avatar: "QkI=", handle: "someone@example.com", has_shared_nickname: bool(true), name: "BB Test"}"#
    )
    pin(
      AccountInterface.serialize(F.contactCard(complete: false, avatarPath: nil)),
      #"{avatar: null, handle: null, has_shared_nickname: bool(false), name: null}"#)
  }

  @Test("PUT /api/v2/webhook/:id sends the record the v1 webhook routes send")
  func webhookMatchesV1() {
    for complete in [true, false] {
      let webhook = F.webhook(complete: complete)
      #expect(
        V2ResponsePinTests.render(AdminInterface.serialize(webhook).json)
          == V2ResponsePinTests.render(webhook.json))
    }
  }
}
