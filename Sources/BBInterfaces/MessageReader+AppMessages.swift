//  MessageReader+AppMessages
//  Reading an iMessage-app balloon back: what its archive says, as this server understands it.
//
//  An extension on the reader because it is a read and needs nothing the reader does not
//  hold. Sending one is `AppBalloonInterface`.

import BBCore
import BBIMessage
import BBIMessageModel
import BBRouteContract
import BBSerialization
import Foundation

extension MessageReader {

  /// An app balloon as this server understands it.
  package struct AppMessage: Sendable {
    package let guid: String
    package let balloonBundleID: String?
    package let appName: String?
    package let appID: Int?
    package let sessionID: String?
    package let summary: String?
    package let caption: String?
    /// The app's own payload, exactly as it was sent. A client that understands the app
    /// better than this server does can work from this alone.
    package let url: String?
    /// Decoded Game Pigeon fields, when the message is one.
    package let gamePigeon: GamePigeonCodec.Payload?
    /// The payload decoded, when it is in one of the shapes this server can read: a
    /// `data:,<base64 JSON>` body, or a query string. A client that wants the raw thing
    /// still has `url`.
    package let payloadJSON: JSONValue?
    package let payloadFields: [(name: String, value: String)]?
  }

  package func appMessage(guid: String) async throws -> AppMessage {
    let row = try await requireMessage(guid)
    guard let bundleID = row.balloonBundleID, !bundleID.isEmpty else {
      throw InterfaceError.invalidRequest("\(guid) is not an app message")
    }
    guard let message = Self.appMessage(from: row) else {
      // MEASURED across every balloon type on a real Mac: the `MSMessageExtensionBalloonPlugin`
      // ones all carry an `MSMessage` archive and decode here, Apple's built-in balloon
      // PROVIDERS do not, because they are not iMessage apps and each has its own format:
      // a rich link is an archived `RichLink`/`LPLinkMetadata`, and Digital Touch and
      // handwriting are not property lists at all. Saying which it is beats "no payload".
      throw InterfaceError.invalidRequest(
        Self.unreadablePayloadReason(bundleID: bundleID, guid: guid))
    }
    return message
  }

  /// A row's app balloon, decoded. Nil when the row has no balloon bundle id or its
  /// `payload_data` is not an `MSMessage` archive.
  ///
  /// Static and synchronous, so the chat.db watcher can project an event with it and the
  /// read routes can project a page with it, without a lookup per row.
  package static func appMessage(from row: IMessageRow) -> AppMessage? {
    guard let bundleID = row.balloonBundleID, !bundleID.isEmpty,
      let envelope = AppMessagePayload.envelope(from: row.payloadData)
    else { return nil }
    let pigeon =
      GamePigeonCodec.isGamePigeon(balloonBundleID: bundleID)
      ? envelope.url.flatMap(GamePigeonCodec.decode(url:))
      : nil
    // Decoded for the caller when the shape allows. Suppressed for Game Pigeon, whose
    // outer query is just `ver` and the scrambled blob: `game_pigeon` is the real answer
    // and showing both would invite a client to read the wrong one.
    var json: JSONValue?
    var fields: [(name: String, value: String)]?
    if pigeon == nil, let url = envelope.url {
      json = AppPayloadURL.decodeJSON(url).flatMap { try? JSONValue.parse($0) }
      if json == nil { fields = AppPayloadURL.decodeFields(url) }
    }
    return AppMessage(
      guid: row.guid, balloonBundleID: bundleID, appName: envelope.appName,
      appID: envelope.appID, sessionID: envelope.sessionID, summary: envelope.summary,
      caption: envelope.caption, url: envelope.url, gamePigeon: pigeon,
      payloadJSON: json, payloadFields: fields)
  }

  /// Why a balloon could not be read, in terms a client can act on.
  static func unreadablePayloadReason(bundleID: String, guid: String) -> String {
    if !bundleID.contains("MSMessageExtensionBalloonPlugin") {
      let alternative =
        bundleID.contains("Handwriting") || bundleID.contains("DigitalTouch")
        ? " Its rendered media is available from `GET /message/:guid/embedded-media`."
        : bundleID.contains("URLBalloonProvider")
          ? " Its link metadata is in the message's own `payloadData`, with `?with=payloadData`."
          : ""
      return
        "\(guid) is a built-in balloon (\(bundleID)), not an iMessage app, so it has no app "
        + "payload to decode." + alternative
    }
    return
      "\(guid) carries no readable app payload; the attachment may not have been downloaded yet"
  }

  /// The key a message object carries its decoded app balloon under.
  ///
  /// camelCase because it sits on the v1 message entity beside `payloadData`; what is
  /// inside it is the v2 object `GET /api/v2/message/app/:guid` answers, keys and all, so a
  /// client reads one shape whichever way it got there.
  package static let appPayloadKey = "appPayload"

  /// `serialized` with `appPayload` added when `row` is an iMessage-app balloon.
  ///
  /// The one place a message object gains the key, so the read routes (behind
  /// `?with=appPayload`), the send reply and the socket's full event payload cannot drift
  /// apart. Only `MSMessageExtensionBalloonPlugin` rows: Apple's built-in balloons (rich
  /// links, Digital Touch, handwriting) are not app messages and are never decoded here,
  /// which also keeps the archive read off every rich-link row of a page.
  ///
  /// The socket's notification payload never carries it: FCM's 4 KB cap is spent on the
  /// chat roster, and a push wakes a client that then reads the message in full anyway.
  ///
  /// Internal: an event reaches it through `MessageAnnouncements`, which decides per kind
  /// whether the socket payload carries it, so no caller outside this module adds it to an
  /// event on its own.
  static func withAppPayload(_ serialized: JSONValue, row: IMessageRow) -> JSONValue {
    guard row.balloonBundleID?.contains("MSMessageExtensionBalloonPlugin") == true,
      let message = appMessage(from: row)
    else { return serialized }
    return serialized.merging([appPayloadKey: serialize(message).json])
  }

  /// The wire form of an app balloon: `GET app/:guid`'s `data`, and `appPayload`'s value.
  package static func serialize(_ message: AppMessage) -> AppMessageResponse {
    AppMessageResponse(
      guid: message.guid, balloonBundleId: message.balloonBundleID, appName: message.appName,
      appId: message.appID, sessionId: message.sessionID, summary: message.summary,
      caption: message.caption, url: message.url,
      payloadJson: message.payloadJSON.map(FreeFormJSON.init),
      payloadFields: message.payloadFields?.map {
        NamedValueResponse(name: $0.name, value: $0.value)
      },
      gamePigeon: message.gamePigeon.map { pigeon in
        GamePigeonResponse(
          version: pigeon.version, game: pigeon.game, gameId: pigeon.gameID,
          // An ORDERED list, not a map: a repeated name is legal in a query string and some
          // games rely on the order. A client wanting a map can build one.
          fields: pigeon.fields.map { NamedValueResponse(name: $0.name, value: $0.value) })
      })
  }
}
