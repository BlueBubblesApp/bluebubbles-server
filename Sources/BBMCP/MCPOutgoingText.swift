//  MCPOutgoingText
//  What a text message carries besides its words: the message it answers, an effect, styled
//  words and a link preview.
//
//  Each is a choice from a closed list or an id a read returned, so none is a second place to
//  put text a reader would not see. All of them need the Private API. A send that asks for
//  one without it is refused and not sent plain: the person asked for a reply, and a message
//  on its own can say something else.

import BBCore
import BBInterfaces
import Foundation

/// The effects Messages' own Send with Effect screen offers, by the names it shows.
package enum MCPMessageEffect: String, Sendable, CaseIterable {
  case slam, loud, gentle
  case invisibleInk = "invisible_ink"
  case echo, spotlight, balloons, confetti, love, lasers, fireworks, celebration

  /// What Messages stores in `expressive_send_style_id`.
  package var styleID: String {
    switch self {
    case .slam: "com.apple.MobileSMS.expressivesend.impact"
    case .loud: "com.apple.MobileSMS.expressivesend.loud"
    case .gentle: "com.apple.MobileSMS.expressivesend.gentle"
    case .invisibleInk: "com.apple.MobileSMS.expressivesend.invisibleink"
    case .echo: "com.apple.messages.effect.CKEchoEffect"
    case .spotlight: "com.apple.messages.effect.CKSpotlightEffect"
    case .balloons: "com.apple.messages.effect.CKHappyBirthdayEffect"
    case .confetti: "com.apple.messages.effect.CKConfettiEffect"
    case .love: "com.apple.messages.effect.CKHeartEffect"
    case .lasers: "com.apple.messages.effect.CKLasersEffect"
    case .fireworks: "com.apple.messages.effect.CKFireworksEffect"
    case .celebration: "com.apple.messages.effect.CKSparklesEffect"
    }
  }
}

package struct MCPOutgoingText: Sendable, Equatable {
  package var text: String
  package var replyTo: String?
  package var effect: MCPMessageEffect?
  package var formatting: [PhraseFormatting] = []
  package var showsLinkPreview = false

  package init(text: String) { self.text = text }

  package var needsPrivateAPI: Bool {
    replyTo != nil || effect != nil || !formatting.isEmpty || showsLinkPreview
  }

  static let formattingLimit = 20

  /// Shared by every tool that writes text: a send and an edit style words the same way.
  static let formattingSchema = MCPSchema.array(
    "Words of the text to style or animate. Text is otherwise sent as typed: Markdown is "
      + "not converted. Needs the Private API and macOS 15 or later.",
    of: MCPSchema.object(
      [
        "words": MCPSchema.string(
          "The words, exactly as they are in text. Every place they appear is styled.",
          length: 1...MCPSendTools.textLimit),
        "styles": MCPSchema.array(
          "Any of these.",
          of: .object([
            "type": .string("string"),
            "enum": .array(PhraseFormatting.styleNames.map { .string($0) }),
          ])),
        "animation": .object([
          "type": .string("string"),
          "enum": .array(PhraseFormatting.effectNames.map { .string($0) }),
        ]),
      ], required: ["words"]))

  static let schema: [String: JSONValue] = [
    "reply_to_message_id": MCPSchema.string(
      "Sends this as a reply to that message, from get_chat_messages, in its thread. Needs "
        + "the Private API."),
    "effect": .object([
      "type": .string("string"),
      "description": .string("Sends the message with an effect. Needs the Private API."),
      "enum": .array(MCPMessageEffect.allCases.map { .string($0.rawValue) }),
    ]),
    "formatting": formattingSchema,
    "link_preview": MCPSchema.boolean(
      "Shows a link in the text as a preview card. Needs the Private API.", default: false),
  ]

  /// Reads the call's text and everything beside it.
  static func read(
    _ arguments: MCPArguments, in chat: MCPChatReference, target: any MCPSendTarget
  ) async throws -> MCPOutgoingText {
    var message = MCPOutgoingText(text: try MCPSendTools.messageText(arguments))
    if let name = try arguments.string("effect", length: 1...32) {
      guard let effect = MCPMessageEffect(rawValue: name) else {
        throw MCPToolFailure(
          "`effect` must be one of: "
            + MCPMessageEffect.allCases.map(\.rawValue).joined(separator: ", ") + ".")
      }
      message.effect = effect
    }
    message.formatting = try formatting(arguments, text: message.text)
    message.showsLinkPreview = try arguments.boolean("link_preview", default: false)
    message.replyTo = try arguments.string(
      "reply_to_message_id", length: MCPSendTools.identifierLimit)
    if message.needsPrivateAPI { try await MCPSendTools.requirePrivateAPI(target) }
    if let id = message.replyTo {
      _ = try await MCPSendTools.requireMessage(id, in: chat, target: target)
    }
    return message
  }

  /// Reads `formatting` for `text`, refusing an entry that could not be applied.
  static func formatting(
    _ arguments: MCPArguments, text: String
  ) throws -> [PhraseFormatting] {
    guard let entries = try arguments.array("formatting", count: 0...formattingLimit) else {
      return []
    }
    let formatting = try entries.map { entry -> PhraseFormatting in
      guard case .object(let fields) = entry, let words = fields["words"]?.stringValue,
        fields.keys.allSatisfy({ ["words", "styles", "animation"].contains($0) })
      else {
        throw MCPToolFailure(
          "Each entry of `formatting` takes `words`, and `styles`, `animation` or both.")
      }
      return PhraseFormatting(
        phrase: words, styles: (fields["styles"]?.arrayValue ?? []).compactMap(\.stringValue),
        effect: fields["animation"]?.stringValue)
    }
    do {
      _ = try PhraseFormatting.ranges(for: formatting, in: text)
    } catch let InterfaceError.invalidRequest(reason) {
      throw MCPToolFailure("`formatting` was refused: \(reason).")
    }
    return formatting
  }
}
