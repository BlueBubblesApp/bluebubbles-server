//  V2ResponsePinTests
//  The exact `data` tree each converted v2 route sends, pinned as a literal.
//
//  These routes' payloads moved from hand-built `JSONValue` trees onto `ResponseShape` types,
//  and the move had to change no byte a client reads. A key-set comparison cannot show that:
//  it is blind to an integer that became a double, to a `null` that became an absent key, and
//  to an absent key that became a `null`, which are the three things an encoder changes
//  without anyone meaning it to. So each payload is compared against a literal tree in a form
//  that keeps all three apart (`Self.render`): `int` and `double` are different words, `null`
//  is written out, and an absent key is simply not there.
//
//  Each route is driven with every optional present and with every optional absent, because
//  the routes differ in what "absent" means: the presentation state and the FaceTime link
//  LEAVE THE KEY OUT, the iCloud state and the sticker send `null`. A shape that got one of
//  those backwards passes every check that only reads the document.

import BBContacts
import BBCore
import BBHandlers
import BBIMessage
import BBInterfaces
import BBPrivateAPIContract
import BBRouteContract
import Foundation
import Testing

@Suite("The converted v2 responses send what they sent before")
struct V2ResponsePinTests {

  /// A tree in a form that tells `int` from `double` and `null` from absent, with keys
  /// sorted so the comparison is of content rather than of dictionary order. `int64` is
  /// written as `int`: the two are the same bytes on the wire.
  static func render(_ value: JSONValue) -> String {
    switch value {
    case .null: "null"
    case .bool(let flag): "bool(\(flag))"
    case .int(let number): "int(\(number))"
    case .int64(let number): "int(\(number))"
    case .double(let number): "double(\(number))"
    case .string(let text): "\"\(text)\""
    case .array(let elements): "[" + elements.map(render).joined(separator: ", ") + "]"
    case .object(let fields):
      "{" + fields.keys.sorted().map { "\($0): \(render(fields[$0]!))" }.joined(separator: ", ")
        + "}"
    }
  }

  private func pin(_ actual: JSONValue, _ expected: JSONValue) {
    #expect(Self.render(actual) == Self.render(expected))
  }

  // MARK: - Stickers

  private func sticker(complete: Bool) -> StickerRow {
    StickerRow(
      identifier: "EADAA97E-1126-409E-9000-74BD19B39E32", shelf: .recent,
      externalURI: "sticker:///user/identifier/8A7657D3-E58A-440B-8FCA-7F4389F49DEA",
      name: complete ? "BB Test" : nil, accessibilityName: complete ? "teal circle" : nil,
      searchText: complete ? "circle" : nil, byteCount: 528, effect: -1,
      createdAt: complete ? Date(timeIntervalSince1970: 1_788_396_119) : nil,
      lastUsedAt: complete ? Date(timeIntervalSince1970: 1_788_396_120) : nil,
      libraryIndex: complete ? 14336 : nil, attributionName: complete ? "Stickers" : nil,
      attributionBundleID: complete ? "com.example.bundle" : nil,
      representations: [
        StickerRepresentationRow(
          identifier: "2E9C7A10-4D3B-41F8-9A62-0C5B7E1D8F44", role: "", uti: "public.png",
          width: 160, height: 160, byteCount: 528, isPreferred: true)
      ])
  }

  private static let representation: JSONValue = .object([
    "identifier": .string("2E9C7A10-4D3B-41F8-9A62-0C5B7E1D8F44"),
    "role": .string(""),
    "uti": .string("public.png"),
    "mime_type": .string("image/png"),
    "width": .double(160),
    "height": .double(160),
    "byte_count": .int(528),
    "is_preferred": .bool(true),
  ])

  @Test("sticker.save, the readable store: every optional present")
  func stickerComplete() {
    pin(
      StickerInterface.serialize(sticker(complete: true)).json,
      .object([
        "identifier": .string("EADAA97E-1126-409E-9000-74BD19B39E32"),
        "shelf": .string("recent"),
        "external_uri": .string(
          "sticker:///user/identifier/8A7657D3-E58A-440B-8FCA-7F4389F49DEA"),
        "kind": .string("user"),
        "name": .string("BB Test"),
        "accessibility_name": .string("teal circle"),
        "search_text": .string("circle"),
        "byte_count": .int(528),
        "effect": .int(-1),
        "created_at": .int(1_788_396_119_000),
        "last_used_at": .int(1_788_396_120_000),
        "library_index": .double(14336),
        "attribution_name": .string("Stickers"),
        "attribution_bundle_id": .string("com.example.bundle"),
        "representations": .array([Self.representation]),
      ]))
  }

  @Test("sticker.save, the readable store: every optional null, never absent")
  func stickerBare() {
    pin(
      StickerInterface.serialize(sticker(complete: false)).json,
      .object([
        "identifier": .string("EADAA97E-1126-409E-9000-74BD19B39E32"),
        "shelf": .string("recent"),
        "external_uri": .string(
          "sticker:///user/identifier/8A7657D3-E58A-440B-8FCA-7F4389F49DEA"),
        "kind": .string("user"),
        "name": .null,
        "accessibility_name": .null,
        "search_text": .null,
        "byte_count": .int(528),
        "effect": .int(-1),
        "created_at": .null,
        "last_used_at": .null,
        "library_index": .null,
        "attribution_name": .null,
        "attribution_bundle_id": .null,
        "representations": .array([Self.representation]),
      ]))
  }

  @Test("sticker.save, the store unreadable: the four-field acknowledgment")
  func stickerUnreadable() {
    pin(
      StickerInterface.serialize(
        SavedSticker(
          identifier: "8A7657D3-E58A-440B-8FCA-7F4389F49DEA",
          externalURI: "sticker:///user/identifier/8A7657D3-E58A-440B-8FCA-7F4389F49DEA",
          byteCount: 528)
      ).json,
      .object([
        "external_uri": .string(
          "sticker:///user/identifier/8A7657D3-E58A-440B-8FCA-7F4389F49DEA"),
        "byte_count": .int(528),
        "shelf": .string("recent"),
        "saved": .bool(true),
      ]))
  }

  @Test("sticker.delete")
  func stickerDeleted() {
    pin(
      StickerInterface.serialize(
        StickerInterface.Deleted(
          identifier: "6D1F0E2A-8C3B-4E5D-9A7F-1B2C3D4E5F60", shelf: .saved,
          removedIdentifiers: [
            "6D1F0E2A-8C3B-4E5D-9A7F-1B2C3D4E5F60", "0B9A8C7D-6E5F-4A3B-8C2D-1E0F9A8B7C6D",
          ])
      ).json,
      .object([
        "identifier": .string("6D1F0E2A-8C3B-4E5D-9A7F-1B2C3D4E5F60"),
        "shelf": .string("saved"),
        "removed_identifiers": .array([
          .string("6D1F0E2A-8C3B-4E5D-9A7F-1B2C3D4E5F60"),
          .string("0B9A8C7D-6E5F-4A3B-8C2D-1E0F9A8B7C6D"),
        ]),
      ]))
  }

  // MARK: - Messages in iCloud

  @Test("icloud/sync: every field known")
  func cloudSyncComplete() {
    pin(
      AccountInterface.serialize(
        CloudSyncState(
          isEnabled: true, isSyncing: true,
          lastSyncDate: Date(timeIntervalSince1970: 1_794_145_008.891),
          isPaused: false, failed: false, statusText: "Syncing 153 messages")
      ).json,
      .object([
        "enabled": .bool(true),
        "syncing": .bool(true),
        "last_sync_at": .int(1_794_145_008_891),
        "paused": .bool(false),
        "failed": .bool(false),
        "status_text": .string("Syncing 153 messages"),
      ]))
  }

  @Test("icloud/sync: what this Mac could not say is null, not absent")
  func cloudSyncBare() {
    pin(
      AccountInterface.serialize(
        CloudSyncState(isEnabled: false, isSyncing: false, lastSyncDate: nil)
      ).json,
      .object([
        "enabled": .bool(false),
        "syncing": .bool(false),
        "last_sync_at": .null,
        "paused": .null,
        "failed": .null,
        "status_text": .null,
      ]))
  }

  // MARK: - Chat presentation

  @Test("chat presentation: every signal present")
  func presentationComplete() {
    pin(
      ChatInterface.serialize(
        ChatPresentationState(
          shouldPresentSpamReasonPicker: true, isReportedAsSpam: false,
          wasDetectedAsSMSSpam: false, wasDetectedAsSpam: true, isKnownChat: false,
          completedInitialChatMessagesLoad: true, isSMSSpamFilteringEnabled: true)
      ).json,
      .object([
        "should_present_spam_reason_picker": .bool(true),
        "is_reported_as_spam": .bool(false),
        "was_detected_as_sms_spam": .bool(false),
        "was_detected_as_spam": .bool(true),
        "is_known_chat": .bool(false),
        "transcript_loaded": .bool(true),
        "sms_spam_filtering_enabled": .bool(true),
      ]))
  }

  @Test("chat presentation: a signal this macOS cannot read is ABSENT, never false or null")
  func presentationBare() {
    pin(
      ChatInterface.serialize(
        ChatPresentationState(
          shouldPresentSpamReasonPicker: nil, isReportedAsSpam: true,
          wasDetectedAsSMSSpam: nil, wasDetectedAsSpam: nil, isKnownChat: nil,
          completedInitialChatMessagesLoad: nil, isSMSSpamFilteringEnabled: nil)
      ).json,
      .object(["is_reported_as_spam": .bool(true)]))
  }

  // MARK: - FaceTime

  private let fullLink = FaceTimeLink(
    url: "https://facetime.apple.com/join#v=1&p=example",
    groupUUID: "9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13", name: "Standup",
    expiresAt: Date(timeIntervalSince1970: 1_788_396_119.4996))
  private let bareLink = FaceTimeLink(url: "https://facetime.apple.com/join#v=1&p=example")
  private let fullCall = FaceTimeCall(
    callUUID: "2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22", status: .outgoing,
    handle: FaceTimeHandle(value: "+12025550143"),
    groupUUID: "9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13", isVideo: true)
  private let bareCall = FaceTimeCall(
    callUUID: "2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22", status: .outgoing)

  private static let fullLinkTree: JSONValue = .object([
    "url": .string("https://facetime.apple.com/join#v=1&p=example"),
    "group_uuid": .string("9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13"),
    "name": .string("Standup"),
    "expiration": .int(1_788_396_119_500),
  ])

  @Test("facetime/call: link and call with every optional present")
  func placedComplete() {
    pin(
      FaceTimeInterface.serialize(placed: fullCall, link: fullLink).json,
      .object([
        "link": Self.fullLinkTree,
        "call": .object([
          "call_uuid": .string("2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22"),
          "status": .string("outgoing"),
          "is_video": .bool(true),
          "address": .string("+12025550143"),
          "group_uuid": .string("9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13"),
        ]),
      ]))
  }

  @Test("facetime/call: an optional the link or call lacks is ABSENT")
  func placedBare() {
    pin(
      FaceTimeInterface.serialize(placed: bareCall, link: bareLink).json,
      .object([
        "link": .object(["url": .string("https://facetime.apple.com/join#v=1&p=example")]),
        "call": .object([
          "call_uuid": .string("2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22"),
          "status": .string("outgoing"),
          // `FaceTimeCall`'s default.
          "is_video": .bool(true),
        ]),
      ]))
  }

  /// The hand-off (v2) and the inherited v1 FaceTime routes send one link shape, built twice:
  /// as a `ResponseShape` for the hand-off and as `JSONValue` for v1, which stays off the
  /// shape encoder. Both are pinned to the same tree.
  @Test(
    "facetime handoff: the inherited `link` string beside the link's own fields",
    arguments: [true, false])
  func handoff(viaShape: Bool) {
    let render: (FaceTimeLink) -> JSONValue = {
      viaShape
        ? FaceTimeInterface.serialize(handoff: $0).json : FaceTimeInterface.serialize(v1: $0)
    }
    pin(
      render(fullLink),
      .object([
        "link": .string("https://facetime.apple.com/join#v=1&p=example"),
        "url": .string("https://facetime.apple.com/join#v=1&p=example"),
        "group_uuid": .string("9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13"),
        "name": .string("Standup"),
        "expiration": .int(1_788_396_119_500),
      ]))
    pin(
      render(bareLink),
      .object([
        "link": .string("https://facetime.apple.com/join#v=1&p=example"),
        "url": .string("https://facetime.apple.com/join#v=1&p=example"),
      ]))
  }

  @Test("A placed call's link is the link the v1 routes send, less their `link` string")
  func linkMatchesV1() {
    for link in [fullLink, bareLink] {
      guard case .object(var inherited) = FaceTimeInterface.serialize(v1: link) else {
        Issue.record("the inherited link is an object")
        continue
      }
      inherited["link"] = nil
      pin(FaceTimeInterface.serialize(link).json, .object(inherited))
    }
  }

  @Test("facetime admit")
  func admitted() {
    pin(
      FaceTimeAdmittedResponse(address: "+12025550143").json,
      .object(["admitted": .bool(true), "address": .string("+12025550143")]))
  }

  // MARK: - Contacts

  private let completeContact = ContactRecord(
    id: "local-1", source: .local, firstName: "Sam", lastName: "Example",
    displayName: "Sam Example", nickname: "S", birthday: "1990-01-01",
    externalID: "contacts-store-4182", phoneNumbers: ["+12025550143"],
    emailAddresses: ["someone@example.com"], hasAvatar: true,
    avatarHash: "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
    updatedAt: Date(timeIntervalSince1970: 1_794_145_008.891))
  private let bareContact = ContactRecord(id: "macos:book-1", source: .macOS)

  @Test("GET /api/v2/contact: a contact with every field")
  func contactComplete() {
    pin(
      ContactInterface.serialize(listed: completeContact).json,
      .object([
        "id": .string("local-1"),
        "sourceType": .string("db"),
        "firstName": .string("Sam"),
        "lastName": .string("Example"),
        "displayName": .string("Sam Example"),
        "nickname": .string("S"),
        "birthday": .string("1990-01-01"),
        "externalId": .string("contacts-store-4182"),
        "phoneNumbers": .array([
          .object(["address": .string("+12025550143"), "id": .null])
        ]),
        "emails": .array([.object(["address": .string("someone@example.com"), "id": .null])]),
        "updatedAt": .int(1_794_145_008_891),
        "hasAvatar": .bool(true),
        "avatarHash": .string(
          "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"),
      ]))
  }

  @Test("GET /api/v2/contact: nickname and birthday ABSENT, the rest null")
  func contactBare() {
    pin(
      ContactInterface.serialize(listed: bareContact).json,
      .object([
        "id": .string("book-1"),
        "sourceType": .string("api"),
        "firstName": .null,
        "lastName": .null,
        "displayName": .null,
        "externalId": .null,
        "phoneNumbers": .array([]),
        "emails": .array([]),
        "updatedAt": .null,
        "hasAvatar": .bool(false),
        "avatarHash": .null,
      ]))
  }

  @Test(
    "A v2 entry is the v1 contact, key for key, without `avatar` and with three of its own",
    arguments: [0, 1])
  func contactMatchesV1(which: Int) {
    // The entry is built field by field rather than from the v1 projection, so this is what
    // keeps the two lists describing one contact the same way: a field added to the v1
    // contact and not to the entry fails here.
    let record = [completeContact, bareContact][which]
    guard case .object(var v1) = ContactInterface.serialize(record) else {
      Issue.record("expected an object")
      return
    }
    v1["avatar"] = nil
    v1["updatedAt"] = record.updatedAt.map { .int64($0.epochMilliseconds) } ?? .null
    v1["hasAvatar"] = .bool(record.hasAvatar)
    v1["avatarHash"] = record.avatarHash.map(JSONValue.string) ?? .null
    pin(ContactInterface.serialize(listed: record).json, .object(v1))
  }

  @Test("A contact picture write answers with the picture fields")
  func avatarState() {
    pin(
      ContactInterface.serialize(avatarOf: completeContact).json,
      .object([
        "id": .string("local-1"),
        "hasAvatar": .bool(true),
        "avatarHash": .string(
          "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"),
        "updatedAt": .int(1_794_145_008_891),
      ]))
    pin(
      ContactInterface.serialize(avatarOf: bareContact).json,
      .object([
        "id": .string("book-1"),
        "hasAvatar": .bool(false),
        "avatarHash": .null,
        "updatedAt": .null,
      ]))
  }
}
