//  AppBalloonInterface+V1
//  The app-balloon, Game Pigeon, poll and sticker sends a request body asks for.
//
//  Beside the request types, for the reason `MessageSender+V1` gives: the handler reads the
//  body and calls, and the mapping is in one place the app and a test can reach without
//  HTTP. Each keeps its route's refusals, their sentences and their order.

import BBCore
import BBPrivateAPIContract
import BBRouteContract
import BBSerialization
import Foundation

extension AppBalloonInterface.AppPayload {

  /// Exactly one payload shape, from `POST /message/app`. `url` is the escape hatch for an
  /// app whose format is neither of the two the server can build; `json` and `fields` save a
  /// client from base64ing or percent-encoding anything itself.
  package init(v1 values: RequestValues) throws {
    if let url = try values.read(MessageSendAppInput.url) {
      self = .url(url)
    } else if let json = try values.read(MessageSendAppInput.json) {
      self = .json(json)
    } else if let fields = try Self.fields(v1: values.read(MessageSendAppInput.fields)) {
      self = .fields(fields)
    } else {
      throw InterfaceError.invalidRequest("one of `url`, `json` or `fields` is required")
    }
  }

  /// `fields` as either an ordered list of `{name, value}` or a plain object.
  ///
  /// The list is the honest form (a query string may repeat a name and some apps care
  /// about order) but an object is what most callers will reach for, so it is accepted and
  /// sorted by name to at least be deterministic. Nil when it is neither.
  package static func fields(v1 value: JSONValue?) throws -> [(name: String, value: String)]? {
    if let array = value?.arrayValue {
      return try array.map { entry in
        guard let name = entry["name"]?.stringValue else {
          throw InterfaceError.invalidRequest("every entry in `fields` needs a `name`")
        }
        return (name: name, value: entry["value"]?.stringValue ?? "")
      }
    }
    if case .object(let map)? = value {
      return map.map { (name: $0.key, value: $0.value.stringValue ?? "") }
        .sorted { $0.name < $1.name }
    }
    return nil
  }
}

extension AppBalloonInterface.SendRequest {

  /// The rest of a `POST /message/app` body, around the payload `AppPayload(v1:)` read.
  package init(v1 values: RequestValues, payload: AppBalloonInterface.AppPayload) throws {
    let chatGUID = try values.require(MessageSendAppInput.chatGuid)
    let balloonBundleID = try values.require(MessageSendAppInput.balloonBundleId)
    self.init(
      chatGUID: chatGUID,
      balloonBundleID: balloonBundleID,
      payload: payload,
      sessionID: try values.read(MessageSendAppInput.sessionId),
      appName: try values.read(MessageSendAppInput.appName),
      appID: try values.read(MessageSendAppInput.appId),
      summary: try values.read(MessageSendAppInput.summary),
      caption: try values.read(MessageSendAppInput.caption),
      previewImage: try values.read(MessageSendAppInput.image).map(
        AppBalloonInterface.AppPreviewImage.init),
      liveLayout: try values.read(MessageSendAppInput.liveLayout) ?? false,
      tempGUID: try values.read(MessageSendAppInput.tempGuid)
    )
  }
}

extension AppBalloonInterface.GamePigeonRequest {

  /// `fields` from a `POST /message/game-pigeon` body: an ORDERED list of `{name, value}`,
  /// or a plain object for the games that do not care about order.
  package static func fields(v1 values: RequestValues) throws -> [(name: String, value: String)] {
    guard
      let fields = try AppBalloonInterface.AppPayload.fields(
        v1: values.read(MessageSendGamePigeonInput.fields))
    else {
      throw InterfaceError.invalidRequest(
        "`fields` is required, as a list of {name, value} or an object")
    }
    return fields
  }

  /// The rest of a Game Pigeon body, around the fields `fields(v1:)` read.
  package init(v1 values: RequestValues, fields: [(name: String, value: String)]) throws {
    let chatGUID = try values.require(MessageSendGamePigeonInput.chatGuid)
    self.init(
      chatGUID: chatGUID,
      version: try values.read(MessageSendGamePigeonInput.version),
      fields: fields,
      sessionID: try values.read(MessageSendGamePigeonInput.sessionId),
      caption: try values.read(MessageSendGamePigeonInput.caption),
      teamID: try values.read(MessageSendGamePigeonInput.teamId),
      previewImage: try values.read(MessageSendGamePigeonInput.image).map(
        AppBalloonInterface.AppPreviewImage.init),
      liveLayout: try values.read(MessageSendGamePigeonInput.liveLayout) ?? false,
      tempGUID: try values.read(MessageSendGamePigeonInput.tempGuid)
    )
  }
}

extension PollInterface.CreateRequest {

  /// A `POST /message/poll` body, around the `options` the route read before claiming its
  /// `tempGuid`.
  package init(v1 values: RequestValues, options: [String]) throws {
    self.init(
      chatGUID: try values.require(MessageCreatePollInput.chatGuid),
      title: try values.read(MessageCreatePollInput.title) ?? "",
      options: options,
      tempGUID: try values.read(MessageCreatePollInput.tempGuid))
  }
}

extension PollInterface.VoteRequest {

  /// A vote body, for the poll the path names.
  package init(v1 values: RequestValues, pollGUID: String, optionIDs: [String]) throws {
    self.init(
      chatGUID: try values.require(MessageVotePollInput.chatGuid), pollGUID: pollGUID,
      optionIDs: optionIDs, tempGUID: try values.read(MessageVotePollInput.tempGuid))
  }
}

extension PollInterface.AddOptionRequest {

  /// An add-option body, for the poll the path names.
  package init(v1 values: RequestValues, pollGUID: String) throws {
    let chatGUID = try values.require(MessageAddPollOptionInput.chatGuid)
    self.init(
      chatGUID: chatGUID, pollGUID: pollGUID,
      text: try values.require(MessageAddPollOptionInput.text),
      tempGUID: try values.read(MessageAddPollOptionInput.tempGuid))
  }
}

extension MessageSender.SendStickerRequest {

  /// A `POST /message/sticker` body, its image already in the upload store at `filePath`.
  ///
  /// Placement is optional and partial: a client that knows where the user dropped the
  /// sticker sends every field; one that only wants "a sticker on this message" sends none
  /// and gets the centered default.
  package init(v1 values: RequestValues, filePath: String) throws {
    let chatGUID = try values.require(MessageSendStickerInput.chatGuid)
    let target = try values.require(MessageSendStickerInput.selectedMessageGuid)
    var placement = StickerPlacement.centered
    if let x = try values.read(MessageSendStickerInput.xScalar) { placement.xScalar = x }
    if let y = try values.read(MessageSendStickerInput.yScalar) { placement.yScalar = y }
    if let scale = try values.read(MessageSendStickerInput.scale) { placement.scale = scale }
    if let rotation = try values.read(MessageSendStickerInput.rotation) {
      placement.rotation = rotation
    }
    if let width = try values.read(MessageSendStickerInput.parentPreviewWidth) {
      placement.parentPreviewWidth = width
    }
    let tempGUID = try values.read(MessageSendStickerInput.tempGuid)
    let partIndex = try values.read(MessageSendStickerInput.partIndex) ?? 0
    self.init(
      chatGUID: chatGUID,
      filePath: filePath,
      targetGUID: target,
      partIndex: partIndex,
      placement: placement,
      // `tapback: true` sends it as a tapback; `remove: true` takes that back.
      asTapback: try values.read(MessageSendStickerInput.tapback) ?? false,
      isRemoval: try values.read(MessageSendStickerInput.remove) ?? false,
      tempGUID: tempGUID
    )
  }
}
