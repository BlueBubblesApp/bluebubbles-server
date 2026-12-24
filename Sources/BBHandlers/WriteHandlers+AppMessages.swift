//  WriteHandlers+AppMessages
//  App balloons and polls: a payload the server builds for an iMessage app, and the
//  polls that are one such app on the wire.
//
//  One slice of `WriteHandlers`; the entry point that registers every slice is in
//  `WriteHandlers.swift`.

import BBCore
import BBDiagnostics
import BBHTTPAPI
import BBInterfaces
import BBPrivateAPIContract
import BBRouteContract
import BBSerialization
import Foundation

extension WriteHandlers {
  static func registerAppMessages(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding & SendDeduplicating
  ) {
    registry.register(.messageAppPayload, reading: context) { request, interfaces in
      let message = try await interfaces.appBalloons.payload(
        guid: try request.requirePathParameter("guid"))
      return .encoded(MessageReader.serialize(message))
    }

    registry.register(.messageSendApp, reading: context) { request, interfaces in
      let values = try request.values()
      // Read before the claim, as it always was: a body with no payload is refused before a
      // duplicate `tempGuid` is.
      let payload = try AppBalloonInterface.AppPayload(v1: values)
      // One `tempGuid`, one send, echoed on the reply and on the matched `new-message`,
      // exactly as `message/text` and `message/multipart` do. See `SendCache`.
      let tempGUID = try values.read(MessageSendAppInput.tempGuid)
      return try await Self.send(
        claiming: SendClaim(tempGUID, for: request, fields: values), on: context,
        interfaces: interfaces,
        reply: .echoingTempGUID
      ) {
        try await interfaces.appBalloons.sendAppMessage(
          try AppBalloonInterface.SendRequest(v1: values, payload: payload))
      }
    }

    registry.register(.messageSendGamePigeon, reading: context) { request, interfaces in
      let values = try request.values()
      let fields = try AppBalloonInterface.GamePigeonRequest.fields(v1: values)
      let tempGUID = try values.read(MessageSendGamePigeonInput.tempGuid)
      return try await Self.send(
        claiming: SendClaim(tempGUID, for: request, fields: values), on: context,
        interfaces: interfaces,
        reply: .echoingTempGUID
      ) {
        try await interfaces.appBalloons.sendGamePigeon(
          try AppBalloonInterface.GamePigeonRequest(v1: values, fields: fields))
      }
    }

    registry.register(.messageCreatePoll, reading: context) { request, interfaces in
      let values = try request.values()
      let options = try values.read(MessageCreatePollInput.options) ?? []
      let tempGUID = try values.read(MessageCreatePollInput.tempGuid)
      return try await Self.send(
        claiming: SendClaim(tempGUID, for: request, fields: values), on: context,
        interfaces: interfaces,
        reply: .echoingTempGUID
      ) {
        try await interfaces.polls.createPoll(
          try PollInterface.CreateRequest(v1: values, options: options))
      }
    }

    registry.register(.messagePoll, reading: context) { request, interfaces in
      let poll = try await interfaces.polls.poll(guid: try request.requirePathParameter("guid"))
      return .encoded(PollInterface.serialize(poll))
    }

    registry.register(.messageAddPollOption, reading: context) { request, interfaces in
      let values = try request.values()
      let tempGUID = try values.read(MessageAddPollOptionInput.tempGuid)
      return try await Self.send(
        claiming: SendClaim(tempGUID, for: request, fields: values), on: context,
        interfaces: interfaces,
        reply: .echoingTempGUID
      ) {
        try await interfaces.polls.addPollOption(
          try PollInterface.AddOptionRequest(
            v1: values, pollGUID: try request.requirePathParameter("guid")))
      }
    }

    registry.register(.messageVotePoll, reading: context) { request, interfaces in
      let values = try request.values()
      // The voter's COMPLETE selection; an empty array retracts every vote.
      let optionIDs = try values.read(MessageVotePollInput.optionIds) ?? []
      let tempGUID = try values.read(MessageVotePollInput.tempGuid)
      return try await Self.send(
        claiming: SendClaim(tempGUID, for: request, fields: values), on: context,
        interfaces: interfaces,
        reply: .echoingTempGUID
      ) {
        try await interfaces.polls.votePoll(
          try PollInterface.VoteRequest(
            v1: values, pollGUID: try request.requirePathParameter("guid"), optionIDs: optionIDs))
      }
    }
  }
}
