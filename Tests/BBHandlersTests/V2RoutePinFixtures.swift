//  V2RoutePinFixtures
//  The synthetic values `V2RouteResponsePinTests` projects, each with every optional present
//  (`complete`) and every optional absent (`bare`).
//
//  Synthetic throughout: example addresses, made-up identifiers and fixed instants, so no pin
//  carries a real address or anybody's content (`TestDataPolicyTests`).

import BBAuth
import BBCore
import BBIMessage
import BBLicenseModel
import BBPrivateAPIContract
import BBSettings
import BBSystem
import Foundation

@testable import BBAppStore
@testable import BBDiagnostics
@testable import BBFaceTime
@testable import BBInterfaces
@testable import BBMedia

enum V2RoutePinFixtures {
  static let instant = Date(timeIntervalSince1970: 1_788_396_119)
  static let later = Date(timeIntervalSince1970: 1_788_399_719)
  static let address = "someone@example.com"

  // MARK: Security

  static func blocked(complete: Bool) throws -> BlockedClient {
    var fields: [String: Any] = [
      "address": "203.0.113.7", "reason": "repeated authentication failures",
      "failureCount": 12, "firstSeen": 1_788_396_119.0, "lastSeen": 1_788_396_180.0,
      "blockedAt": 1_788_396_181.0, "offenseCount": 1,
    ]
    if complete { fields["expiresAt"] = 1_788_399_781.0 }
    return try decode(fields)
  }

  static func allowed(complete: Bool) -> AllowedClient {
    AllowedClient(cidr: "198.51.100.0/24", note: complete ? "office" : nil, createdAt: instant)
  }

  static func failure(complete: Bool) throws -> AuthFailureRecord {
    var fields: [String: Any] = [
      "id": "6F1D2C3B-4A59-4E68-9D7C-1B2A3F4E5D60", "at": 1_788_396_119.0,
      "path": "/api/v1/ping", "reason": "wrong password",
    ]
    if complete { fields["address"] = "203.0.113.7" }
    return try decode(fields)
  }

  /// A Codable record with no public initializer, decoded from its own keys. Dates are
  /// seconds since 1970, which is how these records are stored.
  private static func decode<T: Decodable>(_ fields: [String: Any]) throws -> T {
    let data = try JSONSerialization.data(withJSONObject: fields)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    return try decoder.decode(T.self, from: data)
  }

  // MARK: Alerts

  static func alert(complete: Bool) -> UserAlert {
    var alert = UserAlert(
      id: UUID(uuidString: "0A1B2C3D-4E5F-4061-8273-94A5B6C7D8E9")!, severity: .warning,
      title: "BB test title", body: "BB test body", source: .accessControl, createdAt: instant,
      diagnostics: complete ? Diagnostics(code: "E1", context: ["port": .int(1234)]) : nil,
      actions: complete ? [.openLogs, .relaunch] : [],
      dedupeKey: complete ? AlertKey(rawValue: "bb.test") : nil)
    alert.sequence = 42
    alert.occurrenceCount = complete ? 3 : 1
    alert.lastOccurredAt = complete ? later : instant
    alert.readAt = complete ? later : nil
    return alert
  }

  // MARK: Subscription

  static func subscription(complete: Bool) -> SubscriptionReport {
    SubscriptionReport(
      tier: complete ? SubscriptionTier.shipped.first : nil,
      status: complete ? "unverifiable" : "none",
      subscriptionEndsAt: complete ? later : nil, isPerpetual: false,
      refreshFailingSince: complete ? instant : nil,
      features: complete ? ["beta.feature"] : [], availableTiers: SubscriptionTier.shipped)
  }

  // MARK: Contact card

  static func contactCard(complete: Bool, avatarPath: String?) -> NicknameInfo {
    NicknameInfo(
      handle: complete ? address : nil, name: complete ? "BB Test" : nil,
      hasSharedNickname: complete, avatarPath: avatarPath)
  }

  // MARK: Webhook

  static func webhook(complete: Bool) -> Webhook {
    Webhook(
      id: complete ? 7 : nil, url: "https://example.com/hook",
      events: complete ? #"["new-message","updated-message"]"# : "not json",
      createdAt: instant, followRedirects: complete,
      signingSecretRef: complete ? "webhook.7" : nil)
  }

  // MARK: App messages and polls

  static func appMessage(_ variant: Int) -> MessageReader.AppMessage {
    MessageReader.AppMessage(
      guid: "B0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F",
      balloonBundleID: variant == 0
        ? nil : "com.apple.messages.MSMessageExtensionBalloonPlugin:X:Y",
      appName: variant == 0 ? nil : "BB Test App", appID: variant == 0 ? nil : 1_234,
      sessionID: variant == 0 ? nil : "5D1E2F30-4152-4637-8899-AABBCCDDEEFF",
      summary: variant == 0 ? nil : "BB test summary", caption: variant == 0 ? nil : "BB test",
      url: variant == 0 ? nil : "data:,e30=",
      gamePigeon: variant == 3
        ? GamePigeonCodec.Payload(version: 52, fields: [("game", "8ball"), ("id", "G1")]) : nil,
      payloadJSON: variant == 1
        ? .object(["move": .int(3), "board": .array([.string("x"), .null])]) : nil,
      payloadFields: variant == 2 ? [(name: "a", value: "1"), (name: "b", value: "2")] : nil)
  }

  static func poll(complete: Bool) -> PollInterface.Poll {
    PollInterface.Poll(
      guid: "C0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", title: "BB test poll",
      creatorHandle: complete ? address : nil,
      sessionID: complete ? "5D1E2F30-4152-4637-8899-AABBCCDDEEFF" : nil,
      options: [
        .init(id: "O1", text: "One", creatorHandle: complete ? address : nil, canBeEdited: true)
      ],
      votes: [
        .init(
          guid: "D0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", handle: complete ? address : nil,
          optionIDs: ["O1"], dateMilliseconds: complete ? 1_788_396_119_000 : nil)
      ],
      latestStateGUID: "E0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F")
  }

  // MARK: Chat controls

  static func mute(complete: Bool) -> ChatMuteState {
    ChatMuteState(isMuted: complete, mutedUntil: complete ? later : nil, isIndefinite: false)
  }

  static func filter(complete: Bool) -> ChatFilterState {
    ChatFilterState(
      isFiltered: complete ? 2 : 0, filterCategory: complete ? 3 : nil, isKnownSender: complete,
      isInUnknownSendersFilter: !complete, wasDetectedAsSMSSpam: false, canReportJunk: complete)
  }

  static func spam(complete: Bool) -> ChatSpamResult {
    ChatSpamResult(
      messageCount: complete ? 4 : 0, reportedToCarrier: complete, wasDryRun: !complete,
      filter: filter(complete: complete))
  }

  static func background(_ variant: Int) -> ChatInterface.Background {
    switch variant {
    case 0:
      .available(
        TranscriptBackground.Asset(
          identifier: "BG1", imageData: Data([1, 2, 3]), contentType: "image/heic",
          luminance: 0.25, isHighKey: true, extensionIdentifier: "com.example.backgrounds"))
    case 1:
      .available(
        TranscriptBackground.Asset(
          identifier: "BG1", imageData: Data([1, 2, 3]), contentType: "image/heic",
          luminance: nil, isHighKey: nil, extensionIdentifier: nil))
    case 2: .none
    default: .notDownloaded(identifier: "BG1", downloadRequested: true)
    }
  }

  static func backgroundFetch(complete: Bool) -> ChatInterface.BackgroundFetch {
    ChatInterface.BackgroundFetch(identifier: complete ? "BG1" : nil, available: complete)
  }

  // MARK: Find My

  static func friend(_ variant: Int) -> FindMyFriend {
    let location: FindMyLocation? =
      switch variant {
      case 0:
        FindMyLocation(
          latitude: 38.9, longitude: -77.03, horizontalAccuracy: 12.5, altitude: 20,
          shortAddress: "Washington", longAddress: "Washington, DC", label: "Work",
          lastUpdated: instant, isLocatingInProgress: true, status: .live)
      case 1: FindMyLocation(latitude: 0, longitude: 0, status: .legacy)
      default: nil
      }
    return FindMyFriend(
      handle: address, isSharingWithMe: variant != 2, isFollowingMyLocation: variant == 0,
      location: location)
  }

  static func findMyStatus(complete: Bool) -> FindMyStatus {
    FindMyStatus(
      isAvailable: complete, isProvisioned: complete, isRestricted: false,
      isSharingDisabled: !complete, backend: complete ? .findMyLocate : .none,
      activeDevice: complete ? FindMyDeviceSummary(name: "BB Mac", isThisDevice: true) : nil)
  }

  static let features: [FeatureFlag: Bool] = [
    Features.findMy: true, Features.findMyLocationSharing: false,
  ]

  // MARK: FaceTime

  static func link(complete: Bool) -> FaceTimeLink {
    FaceTimeLink(
      url: "https://facetime.apple.com/join#v=1&p=AAAA",
      groupUUID: complete ? "9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13" : nil,
      name: complete ? "BB test" : nil, expiresAt: complete ? later : nil)
  }

  static func member(complete: Bool) -> FaceTimeMember {
    FaceTimeMember(
      handle: FaceTimeHandle(value: address, displayName: complete ? "BB Test" : nil),
      nickname: complete ? "Guest" : nil, isPending: !complete,
      isWaitingToBeLetIn: !complete, joinedFromLetMeIn: complete, isActive: complete,
      isLightweight: false)
  }

  static func callRecord(complete: Bool) -> CallRecord {
    CallRecord(
      id: "2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22", address: complete ? address : nil,
      displayName: complete ? "BB Test" : nil, date: instant, duration: 61.25,
      isOutgoing: !complete, isAnswered: complete, isVideo: true,
      service: complete ? "com.apple.FaceTime" : nil,
      groupUUID: complete ? "9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13" : nil,
      participants: complete ? [address] : [])
  }

  static func cleanup(complete: Bool) -> FaceTimeCoordinator.CleanupResult {
    FaceTimeCoordinator.CleanupResult(
      links: complete ? ["https://facetime.apple.com/join#v=1&p=AAAA"] : [],
      calls: complete ? ["2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22"] : [], alerts: complete ? 1 : 0,
      failure: complete ? "BB test failure" : nil)
  }

  // MARK: Auth

  static let credentials = ClientCredentials(clientId: "client-1", clientSecret: "secret-1")
  static let grant = AccessTokenGrant(
    accessToken: "token-1", expiresIn: 3_600, scope: "messages:read messages:write")
}
