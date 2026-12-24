//  IMCoreBridge+Messages
//  Changing or asking about a message that already exists: editing, unsending, deleting,
//  and the media a plugin message renders. `MessageMutation` and `MessageQuerying`.
//
//  One role's worth of `IMCoreBridge`; the class and its shared plumbing
//  are in `IMCoreBridge.swift`.

import AppKit
import BBPrivateAPIContract
import Foundation
import HelperShared

extension IMCoreBridge {

  /// Through ChatKit's `CKConversation`, taking a COMPOSITION, not through IMChat's own
  /// edit method. The composition's attributes go into the edited part as they are, so an
  /// edit carries styles and effects the way a send does.
  ///
  /// `backwardCompatibilityText` is accepted and unused: the ChatKit selector has no
  /// parameter for it, and Messages derives what older devices see itself. Kept in the
  /// signature because it is part of the wire contract clients already send.
  package func editMessage(
    _ guid: MessageGUID,
    in chat: ChatIdentifier,
    partIndex: Int,
    newText: String,
    formatting: [FormattedRange],
    backwardCompatibilityText: String
  ) async throws {
    let message = try await IMChatHistory.message(guid: guid.rawValue)
    return try translating {
      // An item that is already one has no `_imMessageItem`; see `IMChatHistory.chatItems`.
      let item =
        IMCoreRuntime.readObject(message, "_imMessageItem", absence: .expected) ?? message
      let composition = try CKCompositions.withText(
        CKCompositions.editedText(newText, formatting: formatting, partIndex: partIndex))
      try requireConversation(chat).editMessage(
        item: item, partIndex: partIndex, composition: composition
      )
    }
  }

  /// `retractMessagePart:` on the CONVERSATION, taking the chat item for the part being
  /// unsent. It addresses a PART: a message with text and an attachment has two, and
  /// unsending one leaves the other standing.
  package func unsendMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int
  ) async throws {
    let part = try await IMChatHistory.messagePartChatItem(
      guid: guid.rawValue, partIndex: partIndex
    )
    return try translating {
      try requireConversation(chat).retractMessagePart(part)
    }
  }

  /// `deleteChatItem:` on the CHAT CONTROLLER, once per part: not `deleteChatItems:` on
  /// IMChat, which is a different operation on different objects.
  ///
  /// Local only: this removes the message from THIS Mac. It is not an unsend: the
  /// recipient keeps their copy.
  ///
  /// The reference builds a `CKChatController` and calls `deleteChatItem:` on it. MEASURED
  /// on macOS 26: that selector still responds (it is inherited from
  /// `CKCoreChatController`) and does nothing. `CKChatController` is a `UIViewController`,
  /// and one constructed headlessly has no loaded view and no chat items to remove, so the
  /// call succeeds against an empty collection. The delete reports success and chat.db is
  /// untouched, which is the worst shape a failure can take.
  ///
  /// `IMChat.deleteChatItems:` is the model-layer equivalent and needs no view at all.
  package func deleteMessage(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    let message = try await IMChatHistory.message(guid: guid.rawValue)
    return try translating {
      let imChat = try IMChatRegistry.requireChat(guid: chat.rawValue)
      // An item that is already one has no `_imMessageItem`; see `IMChatHistory.chatItems`.
      let item =
        IMCoreRuntime.readObject(message, "_imMessageItem", absence: .expected) ?? message
      // MEASURED on macOS 26: `deleteChatItems:` with the items off a freshly loaded
      // message item returns without raising and deletes nothing: three app-message rows
      // stayed in chat.db after three 200s. Those chat items are not the ones the chat's
      // transcript holds, so the chat has nothing to match them against.
      // `deleteIMMessageItems:` takes the MESSAGE ITEM, which is what was loaded, and is
      // the model-layer delete.
      let selector = "deleteIMMessageItems:"
      if IMCoreRuntime.responds(imChat.object, to: selector) {
        try IMCoreRuntime.invoke(imChat.object, selector, [[item]])
        return
      }
      // The delete takes an array whichever shape `_newChatItems` answered in.
      try IMCoreRuntime.invoke(
        imChat.object, "deleteChatItems:", [try IMChatHistory.chatItems(of: item).all])
    }
  }

  /// Delivers a notification Focus would have suppressed: "Notify Anyway" in Messages.
  /// It addresses a CHAT ITEM, not the message item: an earlier pass called
  /// `setShouldNotifyOnSend:` on the message, which is a different property about
  /// outgoing sends and does nothing for this.
  package func notifyAnyways(_ guid: MessageGUID, in chatGUID: ChatIdentifier) async throws {
    let item = try await IMChatHistory.messageItem(guid: guid.rawValue)
    return try translating {
      // The chat GUID from the request is what resolves this, not the item; see the
      // contract. `chat(owning:)` is still asked first so a message that DOES name its
      // chat keeps working, and the request's GUID is the fallback that makes it work
      // at all.
      let chat = try Self.chat(owning: item, fallbackGUID: chatGUID.rawValue)
      // The FIRST part, matching the reference: the notification is for the message,
      // and any of its parts identifies it.
      guard let first = try IMChatHistory.chatItems(of: item).all.first else {
        throw PrivateAPIError.rejectedByMessages(reason: "that message has no parts to notify on")
      }
      try IMCoreRuntime.invoke(
        chat.object, "markChatItemAsNotifyRecipient:", [first]
      )
    }
  }

  /// Digital Touch and handwritten messages carry no text and no ordinary attachment. The
  /// content is a plugin data source, and the media does not exist as a file until the
  /// plugin is asked to GENERATE it: there is no file transfer to look for.
  ///
  /// `generateMedia:` calls back when the asset has been written, and only then does
  /// `assetURL` mean anything.
  package func balloonBundleMediaPath(for guid: MessageGUID) async throws -> String? {
    let item = try await IMChatHistory.messageItem(guid: guid.rawValue)

    let source: AnyObject = try {
      // A balloon message is a single IMTranscriptPluginChatItem, never an array.
      guard let candidate = try IMChatHistory.chatItems(of: item).all.first,
        let dataSource = IMCoreRuntime.readObject(candidate, "dataSource")
      else {
        throw PrivateAPIError.rejectedByMessages(
          reason: "message \(guid.rawValue) is not a plugin message, so it has no media"
        )
      }
      return dataSource
    }()

    // Digital Touch generates on demand; handwriting is already on disk. Distinguished
    // by whether the data source can generate, rather than by class name, so a plugin
    // this port has not seen still works if it follows the same shape.
    if IMCoreRuntime.responds(source, to: "generateMedia:") {
      // `.none`: the completion is a signal that the asset is written, and nothing it
      // passes is read. The outcome is unread too: media generation that fails or never
      // calls back lets the read proceed with whatever the source already holds, which is
      // the same degradation as a source that does not respond to the selector at all.
      await CompletionBridge.call(source, "generateMedia:", shape: .none, timeout: .seconds(20))
    }

    // No media is an answer, not a failure: see `MessageQuerying.balloonBundleMediaPath`.
    return try translating {
      guard let url = try IMCoreRuntime.send(source, "assetURL"),
        let path = IMCoreRuntime.readString(url, "path"),
        !path.isEmpty
      else { return nil }
      return path
    }
  }
}
