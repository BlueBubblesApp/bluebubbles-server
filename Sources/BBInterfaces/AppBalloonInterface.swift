//  AppBalloonInterface
//  Sending iMessage-app balloons, Game Pigeon included.
//
//  One generic send, because every iMessage app works the same way: the message carries a
//  plugin bundle id and an archived `MSMessage` whose `URL` is whatever the app decided. Polls
//  has its own interface because the server understands poll state; everything else is passed
//  through, and the CLIENT decides what a payload means. Reading a balloon back is the
//  reader's (`MessageReader.appMessage(guid:)`).
//
//  Game Pigeon gets one extra convenience: the `data:` URL it uses is a scrambled query
//  string, and no client should have to reimplement that shuffle. What the server does NOT
//  do is model games: `fields` goes out and comes back as an ordered list of name/value
//  pairs, so 8 Ball's physics replay and Word Hunt's letter grid travel equally well.
//  `docs/GAME_PIGEON.md` is the reference.

import BBCore
import BBEvents
import BBIMessage
import BBLicenseModel
import BBPrivateAPI
import BBPrivateAPIContract
import BBSerialization
import BBSystem
import CryptoKit
import Foundation
import Logging

package struct AppBalloonInterface: MessagesBackedInterface {

  /// The roles this interface calls, and no more.
  package typealias Helper = any MessageSending

  let subscription: SubscriptionGate
  /// The helper, reachable only inside `withMessages`; see `MessagesDoor`.
  let door: MessagesDoor<Helper>
  private let reader: MessageReader
  private let sentMessages: SentMessages
  /// Where a preview image is written so Messages can read it; see `AttachmentStaging`.
  private let staging: AttachmentStaging

  package init(
    subscription: SubscriptionGate,
    reader: MessageReader,
    privateAPI: Helper?,
    staging: AttachmentStaging,
    events: EventBus? = nil,
    logger: Logger = Logger(label: "bluebubbles.interface.message")
  ) {
    self.subscription = subscription
    self.door = MessagesDoor(privateAPI, logger: logger)
    self.reader = reader
    self.staging = staging
    self.sentMessages = SentMessages(reader: reader, events: events, logger: logger)
  }

  /// The payload a caller wants sent, in whichever shape suits the app.
  ///
  /// A client should not have to know that Polls base64s its JSON into a `data:,` URL while
  /// Game Pigeon uses a query string, so it can hand over the JSON or the fields and let
  /// the server shape it. `url` stays for an app whose format is neither, which is most of
  /// the ones that just link somewhere.
  package enum AppPayload: Sendable {
    case url(String)
    case json(JSONValue)
    case fields([(name: String, value: String)])

    /// Which parts of a poll payload are absent, for the refusal message.
    ///
    /// Only shaped for the `json` case: a poll's payload is base64 JSON, so a `fields`
    /// query string or a raw `url` is not a poll at all and is reported as such. This does
    /// NOT accept a payload as a poll (nothing sent from this route renders as one) it
    /// only makes the error say what is wrong.
    var missingPollFields: [String] {
      switch self {
      case .url: return ["a JSON body: a poll's payload is base64 JSON, not a URL"]
      case .fields:
        return ["a JSON body: a poll's payload is base64 JSON, not a query string"]
      case .json(let value):
        var missing: [String] = []
        if value["version"]?.intValue == nil { missing.append("`version`") }
        guard let item = value["item"] else { return missing + ["`item`"] }
        // A poll payload is one of two shapes: a definition carrying the options, or a
        // vote carrying the selections. Either is legitimate, so neither alone is missing.
        let options = item["orderedPollOptions"]?.arrayValue
        let votes = item["votes"]?.arrayValue
        if options == nil && votes == nil {
          return missing + ["`item.orderedPollOptions` or `item.votes`"]
        }
        if let options {
          if options.isEmpty { missing.append("any option in `item.orderedPollOptions`") }
          for (index, option) in options.enumerated() {
            if option["text"]?.stringValue?.isEmpty ?? true {
              missing.append("`item.orderedPollOptions[\(index)].text`")
            }
            if option["optionIdentifier"]?.stringValue?.isEmpty ?? true {
              missing.append("`item.orderedPollOptions[\(index)].optionIdentifier`")
            }
          }
        }
        if let votes {
          for (index, vote) in votes.enumerated()
          where vote["voteOptionIdentifier"]?.stringValue?.isEmpty ?? true {
            missing.append("`item.votes[\(index)].voteOptionIdentifier`")
          }
        }
        return missing
      }
    }

    func asURL() throws -> String {
      switch self {
      case .url(let url):
        guard !url.isEmpty else {
          throw InterfaceError.invalidRequest("`url` must not be empty")
        }
        return url
      case .json(let value):
        guard
          let data = try? JSONSerialization.data(
            withJSONObject: value.foundationObject, options: [.sortedKeys, .fragmentsAllowed])
        else {
          throw InterfaceError.invalidRequest("`json` could not be encoded")
        }
        return AppPayloadURL.encodeJSON(data)
      case .fields(let fields):
        guard !fields.isEmpty else {
          throw InterfaceError.invalidRequest("`fields` must not be empty")
        }
        return AppPayloadURL.encodeFields(fields)
      }
    }
  }

  /// Balloons this route REFUSES, because a poll it sends is not a poll.
  ///
  /// This route is deliberately generic: it takes a bundle id and a payload and does not
  /// read the payload. That is right for a third-party app, whose format is its own
  /// business, but it is wrong for a balloon this server builds properly elsewhere, and
  /// the failure is silent. A poll is a live balloon the Polls path builds on a real
  /// `MSMessage` through ChatKit, with the vote and add-option flows that only that path
  /// has; one sent from here with a template layout arrived as a bare balloon reading "Sent
  /// a poll" with an "Add Choice" button and NO OPTIONS, whatever its payload said. Whether
  /// a hand-built archive with `liveLayout` would do better has not been measured, and the
  /// measurement costs a permanent balloon in a real conversation.
  ///
  /// Measured the hard way: two such balloons were sent to a real conversation during
  /// development while testing this route's `json` and `fields` encoders, and they are
  /// still sitting there: past the unsend window, so they cannot be taken back. Refusing
  /// is what stops the next person doing that.
  /// The session a message belongs to: the one the caller named, or a fresh one.
  ///
  /// **An unparsable id is refused, not replaced.** This was
  /// `sessionID.flatMap(UUID.init(uuidString:)) ?? UUID()`, so a malformed id minted a NEW
  /// session: a reply to a game in progress went out as a fresh invitation, answered 200,
  /// with the move lost and nothing saying so. Game Pigeon threads a whole game through this
  /// value, which is what makes a silent substitution worse here than a refusal.
  ///
  /// An ABSENT id still mints one, because that is what a first message is.
  static func session(for sessionID: String?) throws -> UUID {
    guard let sessionID, !sessionID.isEmpty else { return UUID() }
    guard let parsed = UUID(uuidString: sessionID) else {
      throw InterfaceError.invalidRequest(
        "`sessionId` is not a UUID; omit it to start a new session")
    }
    return parsed
  }

  static func refusal(forBalloon bundleID: String, payload: AppPayload) -> String? {
    guard bundleID == PollsApp.balloonBundleID else { return nil }
    var reason =
      "that is the Polls balloon, and a poll sent through this route does not render as "
      + "one. Use `POST /api/v2/message/poll`; it takes `chatGuid` and `options` and "
      + "builds the payload itself"
    // Said as well as the above, not instead of it: a client debugging this deserves to
    // know the payload was wrong too rather than fixing the route and hitting a second
    // wall.
    let missing = payload.missingPollFields
    if !missing.isEmpty {
      reason +=
        ". This payload is also not a poll; it is missing "
        + missing.joined(separator: ", ")
    }
    return reason
  }

  /// A balloon's image, as a client supplies it: checked before anything is written.
  ///
  /// The image a template layout shows, the board or the invite card. It is NOT the `ai`
  /// icon, which the server already copies from a message the app sent here; this is per
  /// message, and only the sender can draw it.
  ///
  /// JPEG, PNG or HEIC, by their bytes rather than by what the caller says: anything else is
  /// a file Messages would attach and the recipient's extension could not show. HEIC is
  /// what Game Pigeon itself sends (a 30 KB one on a genuine invite). Capped, because a
  /// preview is a thumbnail: measured ones run 30 to 65 KB, and a full-resolution photo by
  /// mistake would be sent to every recipient in full.
  package struct AppPreviewImage: Sendable, Equatable {
    package static let maximumBytes = 4 * 1024 * 1024

    package let data: Data
    /// `jpeg`, `png` or `heic`; it becomes the attachment's name, as it does on a genuine one.
    package let fileExtension: String

    package init(data: Data) throws {
      guard !data.isEmpty else {
        throw InterfaceError.invalidRequest("`image` is empty")
      }
      guard data.count <= Self.maximumBytes else {
        throw InterfaceError.invalidRequest(
          "`image` is \(data.count) bytes; a balloon image may be at most "
            + "\(Self.maximumBytes) bytes. Send a thumbnail")
      }
      if data.starts(with: [0xFF, 0xD8, 0xFF]) {
        fileExtension = "jpeg"
      } else if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
        fileExtension = "png"
      } else if Self.isHEIC(data) {
        fileExtension = "heic"
      } else {
        throw InterfaceError.invalidRequest("`image` must be a JPEG, a PNG or a HEIC")
      }
      self.data = data
    }

    /// An ISO base-media `ftyp` box naming a HEIF brand, which is how a HEIC file opens.
    static func isHEIC(_ data: Data) -> Bool {
      let bytes = Array(data.prefix(12))
      guard bytes.count == 12, bytes[4..<8].elementsEqual("ftyp".utf8) else { return false }
      let brand = String(decoding: bytes[8..<12], as: UTF8.self)
      return ["heic", "heix", "hevc", "hevx", "mif1", "msf1"].contains(brand)
    }

    /// From the request's base64, with or without a `data:image/…;base64,` prefix, since
    /// a client holding an image as a data URL will send exactly that.
    package init(base64: String) throws {
      let body =
        base64.hasPrefix("data:")
        ? base64.split(separator: ",", maxSplits: 1).last.map(String.init) ?? ""
        : base64
      guard let data = Data(base64Encoded: body, options: .ignoreUnknownCharacters) else {
        throw InterfaceError.invalidRequest("`image` is not valid base64")
      }
      try self.init(data: data)
    }
  }

  /// What an app balloon send is asked for. One request, as every send takes, rather than
  /// eleven loose parameters.
  package struct SendRequest: Sendable {
    package var chatGUID: String
    package var balloonBundleID: String
    package var payload: AppPayload
    /// The session this turn belongs to; nil starts one. See `sendAppMessage(_:)`.
    package var sessionID: String?
    package var appName: String?
    package var appID: Int?
    package var summary: String?
    package var caption: String?
    package var previewImage: AppPreviewImage?
    /// Write `liveLayoutInfo` into the archive, so the recipient's extension draws its own
    /// view rather than the template. What a current Game Pigeon sends on every message; see
    /// `AppMessagePayload.liveLayoutInfo`.
    package var liveLayout: Bool
    /// The client's correlation token. Echoed on the reply by the handler, and announced on a
    /// `new-message` carrying it, as a text send is: without that a client sees the watcher's
    /// plain `new-message` first, cannot tell it is the balloon it drew a placeholder for, and
    /// draws it twice.
    package var tempGUID: String?

    package init(
      chatGUID: String, balloonBundleID: String, payload: AppPayload, sessionID: String? = nil,
      appName: String? = nil, appID: Int? = nil, summary: String? = nil, caption: String? = nil,
      previewImage: AppPreviewImage? = nil, liveLayout: Bool = false, tempGUID: String? = nil
    ) {
      self.chatGUID = chatGUID
      self.balloonBundleID = balloonBundleID
      self.payload = payload
      self.sessionID = sessionID
      self.appName = appName
      self.appID = appID
      self.summary = summary
      self.caption = caption
      self.previewImage = previewImage
      self.liveLayout = liveLayout
      self.tempGUID = tempGUID
    }
  }

  /// What a Game Pigeon send is asked for: the game's fields, and the parts of the balloon a
  /// caller may override. `version` and `teamID` default to Game Pigeon's own in
  /// `sendGamePigeon(_:)`, so the app and the route send the same thing when neither names one.
  package struct GamePigeonRequest: Sendable {
    package var chatGUID: String
    package var version: Int?
    package var fields: [(name: String, value: String)]
    package var sessionID: String?
    package var caption: String?
    package var teamID: String?
    package var previewImage: AppPreviewImage?
    package var liveLayout: Bool
    /// As on `SendRequest`.
    package var tempGUID: String?

    package init(
      chatGUID: String, version: Int? = nil, fields: [(name: String, value: String)],
      sessionID: String? = nil, caption: String? = nil, teamID: String? = nil,
      previewImage: AppPreviewImage? = nil, liveLayout: Bool = false, tempGUID: String? = nil
    ) {
      self.chatGUID = chatGUID
      self.version = version
      self.fields = fields
      self.sessionID = sessionID
      self.caption = caption
      self.teamID = teamID
      self.previewImage = previewImage
      self.liveLayout = liveLayout
      self.tempGUID = tempGUID
    }
  }

  /// An app balloon already in the database, decoded.
  package func payload(guid: String) async throws -> MessageReader.AppMessage {
    try await subscription.require(.appMessages)
    return try await reader.appMessage(guid: guid)
  }

  /// Sends any app balloon. The payload is the app's own and this server does not read it.
  ///
  /// A send that names a `sessionID` the chat already holds a balloon for goes out as a turn
  /// in that session: linked to the session's first message, which Messages then threads
  /// into one balloon on every device. The caller says which session, never which message:
  /// `AppBalloonReads.appSessionOrigin` finds the first turn, because a client would have
  /// to decode every balloon in the chat to do the same, and a wrong GUID here is a move
  /// that lands as a new game.
  package func sendAppMessage(_ request: SendRequest) async throws -> MessageSender.SendOutcome {
    try await subscription.require(.appMessages)
    let started = ContinuousClock.now
    let chatGUID = request.chatGUID
    let balloonBundleID = request.balloonBundleID
    let sessionID = request.sessionID
    let url = try request.payload.asURL()
    try requireHelper(for: "app messages")
    guard !balloonBundleID.isEmpty else {
      throw InterfaceError.invalidRequest("`balloonBundleId` is required")
    }
    if let refusal = Self.refusal(forBalloon: balloonBundleID, payload: request.payload) {
      throw InterfaceError.invalidRequest(refusal)
    }
    let session = try Self.session(for: sessionID)
    // Only a named session can have a first turn to link to; a minted one is the first turn.
    var origin: String?
    if let sessionID, !sessionID.isEmpty {
      origin = try await reader.appBalloonReads.appSessionOrigin(
        chatGUID: chatGUID, bundleID: balloonBundleID, sessionID: session)
    }
    // The app's own artwork, if this Mac has ever received a message from it. A Mac
    // generally does not have a third-party iMessage app installed, so there is no local
    // icon to read and the balloon draws bare; the app's icon IS in any message it sent
    // here. Best effort: a failed lookup costs an icon, never a send.
    let icon = try? await reader.appBalloonReads.balloonIcon(bundleID: balloonBundleID)

    let payload: Data
    do {
      payload = try AppMessagePayload.encode(
        AppMessagePayload.Contents(
          url: url, sessionID: session, appName: request.appName, appID: request.appID,
          summary: request.summary, caption: request.caption, icon: icon,
          liveLayout: request.liveLayout))
    } catch let error as AppMessageError {
      throw InterfaceError.invalidRequest(error.description)
    }
    // Messages cannot read outside its container; see AttachmentStaging. Staged before
    // `withMessages`, because a write that fails is this server's, not Messages'.
    var previewPath: String?
    if let previewImage = request.previewImage {
      let staged = try staging.stage(
        data: previewImage.data, filename: "preview.\(previewImage.fileExtension)")
      previewPath = staged
    }
    let sent = try await withMessages(for: "app messages") { api in
      try await api.sendAppMessage(
        SendAppMessageRequest(
          chat: ChatIdentifier(chatGUID), balloonBundleID: balloonBundleID, payload: payload,
          summary: request.summary ?? request.caption, previewImagePath: previewPath,
          sessionOriginGUID: origin))
    }
    let outcome = MessageSender.SendOutcome(
      backend: .privateAPI, messageGUID: sent.guid.rawValue,
      message: try await sentMessages.awaitSentMessage(guid: sent.guid.rawValue))
    return await sentMessages.finished(outcome, since: started, tempGUID: request.tempGUID)
  }

  /// Sends a Game Pigeon message from its fields, doing the scramble for the caller.
  ///
  /// `teamID` is part of the balloon bundle id and belongs to the developer, so it is taken
  /// from the message being answered where there is one, and defaults to Game Pigeon's own.
  /// The four fields that never vary for a given install, filled in when a caller omits them.
  ///
  /// The server does NOT model games: that is what lets an unknown Game Pigeon game work
  /// without a server change, and these four are not game state. `sender` identifies the
  /// install, `ios` is the sending OS, and `version`/`tver` are format numbers. A client has
  /// no way to know the right answer for any of them, and omitting them is what produces
  /// "You need to update to the latest version of GamePigeon" on the recipient's device: the
  /// app finds no format number where it expects one. Measured; see `docs/GAME_PIGEON.md`
  /// § 4, where a three-field invite produced exactly that while a complete one was played.
  ///
  /// Prepended in the order genuine payloads carry them, and only where the caller said
  /// nothing: a field the caller supplied keeps its own value AND its own position, because
  /// a reply has to echo the `version` it was answering rather than take the invite default.
  package enum GamePigeonBoilerplate {
    /// `5` on every genuine INVITE seen, and on some moves but not all: a Cup Pong move
    /// read `0` where an 8 Ball move read `5`. So it is not simply invite-versus-move, and
    /// nothing here should pretend to know the rule: a client sending a REPLY should echo
    /// the value it is answering rather than take this default.
    package static let payloadVersion = "5"
    /// `5` on every genuine payload seen, invites and moves alike.
    package static let transportVersion = "5"

    /// The sending OS, as Game Pigeon writes it: `14.6`, `26.5.2`.
    package static var osVersion: String {
      let version = ProcessInfo.processInfo.operatingSystemVersion
      return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    /// This server's `sender`, DERIVED rather than stored.
    ///
    /// Game Pigeon's own senders are per-install and stable: every game from one install
    /// carries the same one, and a reinstall carries a different one. So a server needs an
    /// answer that does not change between messages.
    ///
    /// It is computed from the Mac's `IOPlatformUUID` instead of minted and saved, which
    /// keeps the server stateless: there is no row to write, back up, migrate or reset, and
    /// two servers on two Macs cannot collide. The hash is one-way, so what goes on the wire
    /// reveals nothing about the machine: it is exactly as identifying as a random UUID
    /// would have been, and no more.
    ///
    /// **42 characters: a UUID plus six alphanumerics.** Every genuine payload measured,
    /// across two games and five app versions, sent and received, is that shape. A bare
    /// 36-character UUID is a length Game Pigeon has never produced, and a too-short payload
    /// is what makes the receiving app claim it needs updating.
    package static var sender: String {
      derivedSender(from: MachineIdentity.stableSeed)
    }

    /// Separated from the machine lookup so the derivation itself is testable.
    static func derivedSender(from seed: String) -> String {
      guard !seed.isEmpty else { return "" }
      let digest = Array(SHA256.hash(data: Data(("bluebubbles.gamepigeon.sender:" + seed).utf8)))
      let hex = digest.prefix(16).hexString(.uppercase)
      let groups = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32]
      let characters = Array(hex)
      let uuid = groups.map { String(characters[$0]) }.joined(separator: "-")

      // The suffix is mixed-case alphanumeric in every genuine payload. Taken from the rest
      // of the same digest so it is stable with the UUID half rather than independent of it.
      let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
      let suffix = String(digest.suffix(6).map { alphabet[Int($0) % alphabet.count] })
      return uuid + suffix
    }

    /// Whether a sender looks like one Game Pigeon would write.
    package static func isWellFormedSender(_ sender: String) -> Bool {
      guard sender.count == 42 else { return false }
      return UUID(uuidString: String(sender.prefix(36))) != nil
        && sender.dropFirst(36).allSatisfy { $0.isLetter || $0.isNumber }
    }

    /// Fills in what a client cannot know, and FORCES what only the server can be right about.
    ///
    /// Two different rules, and the difference matters:
    ///
    /// - `version`, `tver` and `ios` are FILLED when absent. A caller's own value wins,
    ///   because a reply has to echo the `version` it is answering and no rule can be
    ///   inferred for it.
    /// - `sender` and the caller's own player slot are FORCED, overwriting whatever arrived.
    ///   There is exactly one correct value for both (this install's identifier) and a
    ///   client cannot know it. Letting a caller supply one would only ever let it be wrong,
    ///   and the obvious way to get it wrong is the common one: relaying a payload that was
    ///   received, which carries the OTHER player's identifier.
    ///
    /// The player slot is `player<N>` where `N` is the payload's own `player` field. That is
    /// not game knowledge: it is the envelope agreeing with itself, and it holds across
    /// every genuine payload measured: three games, seven years, invites and moves, both
    /// directions, twelve for twelve. An invite reads `player=2` with `player2=sender`; a
    /// move reads `player=1` with `player1=sender`.
    package static func applied(
      to fields: [(name: String, value: String)], sender: String
    ) -> [(name: String, value: String)] {
      // An empty sender means nothing was minted, which should not happen, but writing
      // `sender=` would claim an identity of the empty string, so nothing is forced.
      guard !sender.isEmpty else { return filled(fields) }

      var forced = ["sender": sender]
      // The slot the sender occupies in this message, when the payload says which.
      if let player = fields.first(where: { $0.name == "player" })?.value,
        !player.isEmpty, player.allSatisfy(\.isNumber)
      {
        forced["player\(player)"] = sender
      }
      var result = fields.map { field in
        forced[field.name].map { (name: field.name, value: $0) } ?? field
      }

      // A forced field that was not there at all still has to be added. `player<N>` goes
      // directly after `player`, which is where genuine payloads carry it.
      let present = Set(result.map(\.name))
      for (name, value) in forced.sorted(by: { $0.key < $1.key }) where !present.contains(name) {
        if name != "sender", let index = result.firstIndex(where: { $0.name == "player" }) {
          result.insert((name: name, value: value), at: index + 1)
        } else {
          result.insert((name: name, value: value), at: 0)
        }
      }
      return filled(result)
    }

    /// The three a caller may override, prepended in the order genuine payloads carry them.
    private static func filled(
      _ fields: [(name: String, value: String)]
    ) -> [(name: String, value: String)] {
      let present = Set(fields.map(\.name))
      let optional = [
        ("version", payloadVersion), ("tver", transportVersion), ("ios", osVersion),
      ]
      let prefix = optional.filter { !present.contains($0.0) && !$0.1.isEmpty }
        .map { (name: $0.0, value: $0.1) }
      // After `sender` when the sender is already first, which is the genuine order:
      // sender, version, tver, ios, …
      if let first = fields.first, first.name == "sender" {
        return [first] + prefix + fields.dropFirst()
      }
      return prefix + fields
    }
  }

  /// The outer payload format a Game Pigeon send uses when the caller names none: the `ver`
  /// in the URL, and the newest one seen in genuine payloads (docs/GAME_PIGEON.md).
  package static let gamePigeonPayloadVersion = 52

  /// The team id in Game Pigeon's balloon bundle id. It belongs to the developer, so it is
  /// the same on every device; a caller overrides it only for another build of the app.
  package static let gamePigeonTeamID = "EWFNLB79LQ"

  /// Sends a Game Pigeon balloon. `version` and `teamID` default to Game Pigeon's own,
  /// here rather than in a caller, so the app and the route send the same thing when
  /// neither names one.
  package func sendGamePigeon(_ request: GamePigeonRequest) async throws
    -> MessageSender.SendOutcome
  {
    try await subscription.require(.appMessages)
    guard !request.fields.isEmpty else {
      throw InterfaceError.invalidRequest("`fields` must not be empty")
    }
    let teamID = request.teamID ?? Self.gamePigeonTeamID
    let fields = GamePigeonBoilerplate.applied(
      to: request.fields, sender: GamePigeonBoilerplate.sender)
    let url = GamePigeonCodec.encode(
      GamePigeonCodec.Payload(
        version: request.version ?? Self.gamePigeonPayloadVersion, fields: fields))
    return try await sendAppMessage(
      SendRequest(
        chatGUID: request.chatGUID,
        balloonBundleID:
          "com.apple.messages.MSMessageExtensionBalloonPlugin:\(teamID):\(GamePigeonCodec.extensionSuffix)",
        payload: .url(url), sessionID: request.sessionID, appName: "GamePigeon",
        appID: GamePigeonCodec.appStoreID, summary: request.caption, caption: request.caption,
        previewImage: request.previewImage, liveLayout: request.liveLayout,
        tempGUID: request.tempGUID))
  }
}
