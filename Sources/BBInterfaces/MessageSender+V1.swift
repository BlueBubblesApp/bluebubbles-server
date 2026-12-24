//  MessageSender+V1
//  The send requests a v1 body asks for, and the one a stored schedule asks for.
//
//  Beside the request types rather than in the handlers, so every caller that turns a body
//  into a send turns it the same way: `message/text` and Send Later share the fields a text
//  send carries, and the scheduler shares the field names. They were three copies of one
//  mapping in two modules, each a little different from the others for no reason a client
//  could see. Each mapper reads the body through `RequestValues` and refuses with
//  `InterfaceError.invalidRequest`, the same 400 envelope the handlers' `BadRequest` gave;
//  `RequestMapperRefusalTests` holds that.
//
//  Each keeps its route's refusal ORDER, which is part of what a client sees: the first
//  missing field is the one named.
//
//  Every field is read through the route's declared input (`MessageSendTextInput` and the
//  rest, in BBRouteContract). The text route and Send Later share a mapping and not a
//  declaration, so the shared half takes the route's own fields as a `TextFields`.

import BBCore
import BBMedia
import BBPrivateAPIContract
import BBRouteContract
import BBSerialization
import Foundation

extension MessageSender.SendTextRequest {

  /// The send a `POST /message/text` body asks for.
  ///
  /// It reads the wire and refuses what only the wire can get wrong; what makes a send LEGAL
  /// is `requireContent()`, which `sendText` applies for every caller, so Send Later, the
  /// scheduler and this route cannot disagree about it.
  ///
  /// `message: "present|string"` in the reference's message validator means the KEY must
  /// exist and an empty string satisfies it, so presence is checked here and emptiness is
  /// not. `ddScan` and `attributedBody` imply the Private API by being present, which only
  /// the body can tell, so that is carried on the request as `impliesPrivateAPI`.
  package init(v1 values: RequestValues) throws {
    let fields = TextFields.text
    let (chatGUID, text) = try Self.addressedText(values, fields)

    let forced = try MessageSender.SendBackend(v1Method: values.read(MessageSendTextInput.method))

    try self.init(v1: values, fields, chatGUID: chatGUID, text: text)
    self.forcedBackend = forced
    self.tempGUID = try values.read(MessageSendTextInput.tempGuid)
    // PRESENCE, whatever the value: `"ddScan": "yes"` reads as no boolean and still asks for
    // the Private API. `attributedBody` is read for its presence alone: its value is not
    // sent, which its declaration says.
    self.impliesPrivateAPI =
      values[MessageSendTextInput.ddScan.name] != nil
      || values[MessageSendTextInput.attributedBody.name] != nil
  }

  /// The send a `POST /message/schedule` (Send Later) body asks for: the text send's fields,
  /// and the delivery time in epoch MILLISECONDS, the unit every other date on this API uses.
  ///
  /// Forced onto the Private API: Apple's scheduling is a helper capability AppleScript
  /// cannot express, and the interface refuses rather than sending now.
  package static func sendLater(v1 values: RequestValues) throws -> Self {
    let fields = TextFields.sendLater
    let (chatGUID, text) = try addressedText(values, fields)
    guard let milliseconds = try values.read(MessageSendLaterInput.scheduledFor) else {
      throw InterfaceError.invalidRequest("`scheduledFor` is required, as epoch milliseconds")
    }
    var request = try Self(v1: values, fields, chatGUID: chatGUID, text: text)
    request.scheduledFor = Date(epochMilliseconds: milliseconds)
    request.forcedBackend = .privateAPI
    return request
  }

  /// The send a stored `send-message` schedule asks for, when it comes due.
  ///
  /// Lenient where the routes are strict, deliberately: the payload was accepted when it was
  /// scheduled, and a field that reads differently now is not a reason to drop the message.
  /// Absent text is the empty string, which `requireContent()` then refuses as it would for
  /// any caller. Nil when the payload names no chat.
  package init?(scheduledPayload payload: JSONValue) {
    guard let chatGUID = payload["chatGuid"]?.stringValue, !chatGUID.isEmpty else { return nil }
    self.init(
      chatGUID: chatGUID,
      text: payload["message"]?.stringValue ?? "",
      subject: payload["subject"]?.stringValue,
      effectID: payload["effectId"]?.stringValue,
      replyToGUID: payload["selectedMessageGuid"]?.stringValue,
      // `parsedInteger`, which reads `2`, `2.0` and `"2"` alike, as the route that accepted it
      // did; `intValue` answered nil for the last two and replied to the first part instead.
      partIndex: payload["partIndex"]?.parsedInteger ?? 0
    )
  }

  /// `chatGuid`, then `message`, in that order: the two refusals every v1 text send opens
  /// with. `message` is PRESENT, not non-empty: a subject-only send (`message: ""` with a
  /// subject) is answered 200 by the reference.
  private static func addressedText(
    _ values: RequestValues, _ fields: TextFields
  ) throws -> (String, String) {
    let chatGUID = try values.require(fields.chatGuid)
    guard let text = try values.read(fields.message) else {
      throw InterfaceError.invalidRequest(RequestValues.missing(fields.message.name))
    }
    return (chatGUID, text)
  }

  /// The association and the Private API extras, which both routes read the same way.
  private init(
    v1 values: RequestValues, _ fields: TextFields, chatGUID: String, text: String
  ) throws {
    self.init(
      chatGUID: chatGUID,
      text: text,
      subject: try values.read(fields.subject),
      effectID: try values.read(fields.effectId),
      replyToGUID: try values.read(fields.selectedMessageGuid),
      partIndex: try values.read(fields.partIndex) ?? 0,
      // `ddScan` is the v1 name, and the one clients send.
      scanForLinks: try values.read(fields.ddScan) ?? false,
      // The reference's `textFormatting` (styles by range) with `effect` added.
      formatting: try TextFormattingBody.parse(try values.read(fields.textFormatting))
    )
  }

  /// The text fields as one route declares them. The text route and Send Later read the
  /// same fields the same way, each through its own declaration, so one route's rules and
  /// document cannot stand in for the other's.
  private struct TextFields {
    let chatGuid: InputField<String>
    let message: InputField<String>
    let subject: InputField<String>
    let effectId: InputField<String>
    let selectedMessageGuid: InputField<String>
    let partIndex: InputField<Int>
    let ddScan: InputField<Bool>
    let textFormatting: InputField<JSONValue>

    static let text = TextFields(
      chatGuid: MessageSendTextInput.chatGuid,
      message: MessageSendTextInput.message,
      subject: MessageSendTextInput.subject,
      effectId: MessageSendTextInput.effectId,
      selectedMessageGuid: MessageSendTextInput.selectedMessageGuid,
      partIndex: MessageSendTextInput.partIndex,
      ddScan: MessageSendTextInput.ddScan,
      textFormatting: MessageSendTextInput.textFormatting)

    static let sendLater = TextFields(
      chatGuid: MessageSendLaterInput.chatGuid,
      message: MessageSendLaterInput.message,
      subject: MessageSendLaterInput.subject,
      effectId: MessageSendLaterInput.effectId,
      selectedMessageGuid: MessageSendLaterInput.selectedMessageGuid,
      partIndex: MessageSendLaterInput.partIndex,
      ddScan: MessageSendLaterInput.ddScan,
      textFormatting: MessageSendLaterInput.textFormatting)
  }
}

extension MessageSender.SendBackend {

  /// The backend a v1 `method` forces, or nil when it forces none.
  ///
  /// `method` is how a client forces AppleScript on a server that has the Private API: the
  /// Flutter client sends `apple-script` for every attachment unless its own "Private API
  /// Attachment Send" switch is on, and the person who turned that off meant it. Read by the
  /// text send and both attachment sends, so the three cannot accept different spellings.
  package init?(v1Method method: String?) throws {
    switch method?.lowercased() {
    case "apple-script", "applescript": self = .appleScript
    case "private-api", "privateapi": self = .privateAPI
    case .some(let other): throw InterfaceError.invalidRequest("unknown send method `\(other)`")
    case nil: return nil
    }
  }
}

extension MessageSender.SendAttachmentRequest {

  /// The send a `POST /message/attachment` body asks for, its file already in the upload
  /// store at `filePath`.
  ///
  /// `method` forces a backend, and the reference's validator overrides it with the Private
  /// API when any association is present; `sendAttachment` does the same by sending those
  /// through the multipart action, which is the helper's. `tempGuid`
  /// is carried for the EVENT, not the reply: the reference's attachment send awaits its row
  /// under this id (`attachmentGuid: tempGuid`) and emits `new-message` carrying it.
  package init(v1 values: RequestValues, filePath: String) throws {
    let chatGUID = try values.require(MessageSendAttachmentInput.chatGuid)
    self.init(
      chatGUID: chatGUID,
      filePath: filePath,
      isAudioMessage: try values.read(MessageSendAttachmentInput.isAudioMessage) ?? false,
      subject: try values.read(MessageSendAttachmentInput.subject),
      effectID: try values.read(MessageSendAttachmentInput.effectId),
      replyToGUID: try values.read(MessageSendAttachmentInput.selectedMessageGuid),
      partIndex: try values.read(MessageSendAttachmentInput.partIndex),
      tempGUID: try values.read(MessageSendAttachmentInput.tempGuid),
      forcedBackend: try MessageSender.SendBackend(
        v1Method: values.read(MessageSendAttachmentInput.method))
    )
  }

  /// The send a completing `attachment/chunk` request makes, its slices assembled at
  /// `filePath`.
  ///
  /// The fields the reference forwards to its attachment send, `method` among them, read
  /// from the completing request as the reference reads them. `isAudioMessage` is
  /// `truthy`, because the reference's message validator coerces it with `isTruthyBool`, so
  /// `"true"` is an audio message there.
  ///
  /// `tempGUID` is the TRANSFER id. The reference awaits a chunked send's row under
  /// `attachmentGuid` exactly as it awaits `/message/attachment`'s under `tempGuid`, so the
  /// `new-message` it emits when the row appears carries `tempGuid: <attachmentGuid>`.
  package static func chunk(
    v1 values: RequestValues, chatGUID: String, filePath: String, transferID: String
  ) throws -> Self {
    Self(
      chatGUID: chatGUID,
      filePath: filePath,
      isAudioMessage: try values.read(MessageSendAttachmentChunkInput.isAudioMessage) ?? false,
      subject: try values.read(MessageSendAttachmentChunkInput.subject),
      effectID: try values.read(MessageSendAttachmentChunkInput.effectId),
      replyToGUID: try values.read(MessageSendAttachmentChunkInput.selectedMessageGuid),
      partIndex: try values.read(MessageSendAttachmentChunkInput.partIndex),
      tempGUID: transferID,
      forcedBackend: try MessageSender.SendBackend(
        v1Method: values.read(MessageSendAttachmentChunkInput.method))
    )
  }
}

extension MessageSender.SendMultipartRequest {

  /// The send a `POST /message/multipart` body asks for.
  ///
  /// Each part's file is confined to the upload store and presented under the name the part
  /// gives it; see `parts(v1:uploads:)`.
  package init(v1 values: RequestValues, uploads: UploadStore) throws {
    let chatGUID = try values.require(MessageSendMultipartInput.chatGuid)
    let parts = try Self.parts(v1: values, uploads: uploads)
    self.init(
      chatGUID: chatGUID,
      parts: parts,
      subject: try values.read(MessageSendMultipartInput.subject),
      effectID: try values.read(MessageSendMultipartInput.effectId),
      replyToGUID: try values.read(MessageSendMultipartInput.selectedMessageGuid),
      partIndex: try values.read(MessageSendMultipartInput.partIndex),
      // Forwarded on multipart too.
      scanForLinks: try values.read(MessageSendMultipartInput.ddScan) ?? false,
      tempGUID: try values.read(MessageSendMultipartInput.tempGuid)
    )
  }

  /// `parts` as the multipart route reads them: in order, each path confined, each file under
  /// the name the part gives it.
  ///
  /// Order is the whole point of this route, so `parts` is read as an array and kept in the
  /// order it arrived. A part with neither text nor an attachment is rejected rather than
  /// skipped: silently dropping it would renumber every part after it, and mention indices
  /// are positional.
  package static func parts(v1 values: RequestValues, uploads: UploadStore) throws
    -> [MessagePart]
  {
    try (values.read(MessageSendMultipartInput.parts) ?? []).map { part -> MessagePart in
      let text = part["text"]?.stringValue
      // `attachment` is the reference's key for the path `attachment/upload` answered with
      // (it joins it onto the upload directory); `filePath` and `attachmentPath` are ours.
      // `confined` resolves the relative form.
      let named =
        part["filePath"]?.stringValue ?? part["attachmentPath"]?.stringValue
        ?? part["attachment"]?.stringValue
      guard text != nil || named != nil else {
        throw InterfaceError.invalidRequest("every part needs `text` or `filePath`")
      }
      // The second `filePath` door, confined like the first: this one is per PART, so it is
      // reachable once per element of the array. `name` is what the recipient sees, and it
      // outranks the uploaded file's own name as it does in the reference. Optional here
      // where the reference requires it: without one the file keeps its upload name.
      let path = try named.map {
        try uploads.sendable($0, presentedAs: part["name"]?.stringValue)
      }
      return MessagePart(
        text: text,
        attachmentPath: path,
        mention: part["mention"]?.stringValue,
        formatting: try TextFormattingBody.parse(part["textFormatting"])
      )
    }
  }
}
