//  RequestMapperRefusalTests
//  A request mapper's refusal is the response its route's handler always sent.
//
//  The v1 and v2 body mappers moved from the handlers to beside the request types in
//  BBInterfaces (`MessageSender.SendTextRequest.init(v1:)` and its siblings), and their
//  refusals moved from `BadRequest` to `InterfaceError.invalidRequest` with them. The status,
//  `error.type` and both sentences are what a client branches on and shows, so each refusal
//  is rendered as the server renders it and compared, byte for byte, with the envelope the
//  handler's own `BadRequest` with that sentence produced.

import BBCore
import BBHTTPAPI
import BBHandlers
import BBInterfaces
import BBMedia
import Foundation
import Logging
import Testing

@Suite("Request mapper refusals")
struct RequestMapperRefusalTests {

  private static let chat = "iMessage;-;+12025550143"

  private static func values(_ object: [String: JSONValue]) -> RequestValues {
    RequestValues(.object(object))
  }

  private static func uploads() -> UploadStore {
    UploadStore(
      directory: FileManager.default.temporaryDirectory
        .appendingPathComponent("bb-mapper-refusal-\(UUID().uuidString)"))
  }

  /// Each mapper with a body it refuses, and the sentence its handler refused it with.
  private static let cases: [(name: String, sentence: String, map: @Sendable () throws -> Void)] = [
    (
      "text: chatGuid", "The chatGuid field is required.",
      { _ = try MessageSender.SendTextRequest(v1: values(["message": .string("hi")])) }
    ),
    (
      "text: message", "The message field is required.",
      { _ = try MessageSender.SendTextRequest(v1: values(["chatGuid": .string(chat)])) }
    ),
    (
      "text: method", "unknown send method `carrier-pigeon`",
      {
        _ = try MessageSender.SendTextRequest(
          v1: values([
            "chatGuid": .string(chat), "message": .string("hi"),
            "method": .string("carrier-pigeon"),
          ]))
      }
    ),
    (
      "text: partIndex", "`partIndex` must be a whole number this server can carry",
      {
        _ = try MessageSender.SendTextRequest(
          v1: values([
            "chatGuid": .string(chat), "message": .string("hi"), "partIndex": .double(1.5),
          ]))
      }
    ),
    (
      "text: textFormatting", "textFormatting must be an array",
      {
        _ = try MessageSender.SendTextRequest(
          v1: values([
            "chatGuid": .string(chat), "message": .string("hi"),
            "textFormatting": .string("bold"),
          ]))
      }
    ),
    (
      "send later: scheduledFor", "`scheduledFor` is required, as epoch milliseconds",
      {
        _ = try MessageSender.SendTextRequest.sendLater(
          v1: values(["chatGuid": .string(chat), "message": .string("hi")]))
      }
    ),
    (
      "multipart: part", "every part needs `text` or `filePath`",
      {
        _ = try MessageSender.SendMultipartRequest(
          v1: values(["chatGuid": .string(chat), "parts": .array([.object([:])])]),
          uploads: uploads())
      }
    ),
    (
      "app: payload", "one of `url`, `json` or `fields` is required",
      { _ = try AppBalloonInterface.AppPayload(v1: values([:])) }
    ),
    (
      "app: field name", "every entry in `fields` needs a `name`",
      {
        _ = try AppBalloonInterface.AppPayload(
          v1: values(["fields": .array([.object(["value": .string("1")])])]))
      }
    ),
    (
      "app: balloonBundleId", "The balloonBundleId field is required.",
      {
        _ = try AppBalloonInterface.SendRequest(
          v1: values(["chatGuid": .string(chat)]), payload: .url("data:,x"))
      }
    ),
    (
      "game pigeon: fields", "`fields` is required, as a list of {name, value} or an object",
      { _ = try AppBalloonInterface.GamePigeonRequest.fields(v1: values([:])) }
    ),
    (
      "poll: text", "The text field is required.",
      {
        _ = try PollInterface.AddOptionRequest(
          v1: values(["chatGuid": .string(chat)]), pollGUID: "poll")
      }
    ),
    (
      "sticker: target", "The selectedMessageGuid field is required.",
      {
        _ = try MessageSender.SendStickerRequest(
          v1: values(["chatGuid": .string(chat)]), filePath: "/tmp/sticker.png")
      }
    ),
    (
      "alerts: ids", "No alert IDs provided!",
      { _ = try AdminInterface.requireAlertIdentifiers(v1: .object([:])) }
    ),
    (
      "webhook: secret", "Webhook signing_secret must be a string!",
      { _ = try AdminInterface.webhookSigningSecret(v1: values(["signing_secret": .int(1)])) }
    ),
    (
      "webhook: events", "Webhook events must be an array!",
      { _ = try AdminInterface.webhookEventNames(v1: .string("new-message")) }
    ),
    (
      "message query: where", "This server cannot apply the filter \"no such statement\".",
      {
        _ = try MessageReader.Query(
          v1: values(["where": .array([.object(["statement": .string("no such statement")])])]))
      }
    ),
    (
      "chunk: slice", "Chunk not provided or was empty!",
      { _ = try ChunkedAttachmentUpload.Chunk(v1: values([:]), bytes: nil) }
    ),
    (
      "chunk: index", "Chunk index cannot be greater than or equal to total chunks!",
      {
        _ = try ChunkedAttachmentUpload.Chunk(
          v1: values([
            "attachmentGuid": .string("transfer"), "name": .string("clip.bin"),
            "chunkIndex": .int(3), "totalChunks": .int(3),
          ]), bytes: .data(Data("x".utf8)))
      }
    ),
    (
      "contact query: addresses", "Addresses must be an array of strings!",
      { _ = try ContactInterface.addresses(v1: .string("someone@example.com")) }
    ),
    (
      "sticker list: source", "`source` must be `saved`, `recent` or `all`; not `pinned`",
      { _ = try StickerInterface.shelves(v1: "pinned") }
    ),
  ]

  @Test("Every moved refusal renders exactly as the handler's BadRequest did")
  func refusalsAreUnchangedOnTheWire() throws {
    let logger = Logger(label: "test.request-mapper-refusals")
    for (name, sentence, map) in Self.cases {
      do {
        try map()
        Issue.record("\(name) should have been refused")
      } catch {
        #expect(error as? InterfaceError == .invalidRequest(sentence), "\(name)")
        let ours = ErrorRenderer.render(error, logger: logger)
        let before = ErrorRenderer.render(BadRequest(sentence), logger: logger)
        #expect(ours.status == before.status, "\(name)")
        // Compared as JSON values, not bytes: the encoder's key order is not part of what a
        // client reads.
        let oursJSON = try JSONValue.parse(try ours.envelope.encoded())
        let beforeJSON = try JSONValue.parse(try before.envelope.encoded())
        #expect(oursJSON == beforeJSON, "\(name): the envelope differs from the handler's")
      }
    }
  }
}
