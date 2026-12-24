//  WriteHandlers+Mutation
//  Changing a message that exists: reactions, stickers, edits, unsends, notifications, and
//  the media an app balloon generated.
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
  static func registerMutation(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding & UploadStoring & SendDeduplicating
  ) {
    registry.register(.messageReact, reading: context) {
      try await messageReact($0, interfaces: $1)
    }
    registry.register(.messageSendSticker, reading: context) {
      try await messageSendSticker($0, interfaces: $1, context: context)
    }
    registry.register(.messageEdit, reading: context) { try await messageEdit($0, interfaces: $1) }
    registry.register(.messageUnsend, reading: context) {
      try await messageUnsend($0, interfaces: $1)
    }
    registry.register(.messageNotify, reading: context) {
      try await messageNotify($0, interfaces: $1)
    }
    registry.register(.messageEmbeddedMedia, reading: context) {
      try await messageEmbeddedMedia($0, interfaces: $1)
    }
  }

  private static func messageReact(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let values = try request.values()
    // One sentence for all three, declared on the fields. The validation layer refuses an
    // absent or empty one first, in validatorjs's wording, so this is a backstop.
    let chatGUID = try values.require(MessageReactInput.chatGuid)
    let target = try values.require(MessageReactInput.selectedMessageGuid)
    let reaction = try values.require(MessageReactInput.reaction)
    let sent = try await interfaces.sender.react(
      chatGUID: chatGUID,
      targetGUID: target,
      reaction: reaction,
      partIndex: try values.read(MessageReactInput.partIndex) ?? 0,
      // `reaction: "emoji"` (or `"-emoji"`) plus the emoji itself. Additive: the
      // reference's route knows only the six named tapbacks.
      emoji: try values.read(MessageReactInput.emoji)
    )
    // The tapback's OWN message, not the one it reacts to. No error check: the
    // reference's reaction route answers 200 whatever the row's `error` says.
    return try Self.sendResult(sent, interfaces: interfaces, reply: .message)
  }

  private static func messageSendSticker(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces,
    context: some InterfaceProviding & UploadStoring & SendDeduplicating
  ) async throws -> RouteResult {
    // The same form the attachment route takes (the sticker image under `attachment`,
    // everything else as string fields) or a JSON `filePath` for a staged file.
    let body = try UploadedFileBody.parse(
      request, filePart: "attachment", uploads: context.uploads
    )
    // A file that came in this form is deleted once the send ends; Messages has its own.
    return try await body.sending(from: context.uploads) {
      try await sendSticker(body, request: request, interfaces: interfaces, context: context)
    }
  }

  private static func sendSticker(
    _ body: UploadedFileBody,
    request: APIRequestContext,
    interfaces: ServerInterfaces,
    context: some SendDeduplicating
  ) async throws -> RouteResult {
    let values = body.values
    let sticker = try MessageSender.SendStickerRequest(v1: values, filePath: body.path)

    // One `tempGuid`, one send, echoed on the reply and on the matched `new-message`, as
    // the attachment route does. `react` takes none; this differs because it carries a
    // file, so it is the send a client is likeliest to time out on and repeat. Optional:
    // without one nothing is claimed and nothing is echoed. See `SendCache`.
    //
    // The sticker's OWN message, as `react` answers with the tapback's. No error check,
    // matching the attachment route it takes its file from.
    return try await Self.send(
      claiming: SendClaim(sticker.tempGUID, for: request, fields: values), on: context,
      interfaces: interfaces,
      reply: .echoingTempGUID
    ) {
      try await interfaces.sender.sendSticker(sticker)
    }
  }

  private static func messageEdit(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let guid = try request.requirePathParameter("guid")
    let values = try request.values()
    let text = try values.require(MessageEditInput.editedMessage)
    let edited = try await interfaces.editor.edit(
      guid: guid,
      partIndex: try values.read(MessageEditInput.partIndex) ?? 0,
      newText: text,
      formatting: try TextFormattingBody.parse(try values.read(MessageEditInput.textFormatting)),
      // What a recipient on an older OS sees, since they cannot render an edit.
      // Defaulted rather than required: clients that omit it still work, and the
      // fallback text is what the reference uses.
      // `backwardsCompatibilityMessage` IS THE WIRE NAME: the reference reads it off the
      // body, the Flutter client sends it, and this server's OpenAPI schema documents it.
      // Reading any other spelling discards whatever the user typed as the fallback and
      // sends the default below in its place, on every edit through this route.
      //
      // `backwardsCompatMessage` stays accepted as an alias on the declaration: it costs
      // one line, and a client or script written against this server's behavior rather
      // than against the reference should not silently lose the field.
      backwardCompatibilityText: try values.read(MessageEditInput.backwardsCompatibilityMessage)
        ?? "Edited to \u{201C}\(text)\u{201D}"
    )
    return try Self.sendResult(edited, interfaces: interfaces, reply: .message)
  }

  private static func messageUnsend(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let guid = try request.requirePathParameter("guid")
    let values = try request.values()
    let unsent = try await interfaces.editor.unsend(
      guid: guid, partIndex: try values.read(MessageUnsendInput.partIndex) ?? 0
    )
    return try Self.sendResult(unsent, interfaces: interfaces, reply: .message)
  }

  private static func messageNotify(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let notified = try await interfaces.editor.notify(
      guid: try request.requirePathParameter("guid")
    )
    return try Self.sendResult(notified, interfaces: interfaces, reply: .message)
  }

  private static func messageEmbeddedMedia(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let guid = try request.require(MessageEmbeddedMediaInput.guid)
    let path = try await interfaces.editor.embeddedMediaPath(guid: guid)
    return .file(
      path: path,
      filename: (path as NSString).lastPathComponent,
      contentType: FileTypes.mimeType(for: path)
    )
  }
}
