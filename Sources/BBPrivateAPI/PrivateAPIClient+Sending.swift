//  PrivateAPIClient+Sending
//  The roles that put something new into a chat: `MessageSending`, `PollControl` and
//  `StickerLibrary`. Every send answers with the `SentMessage` the helper confirmed, decoded
//  by its one codec (`Replies.swift`), so a sent GUID is read the same way for every kind of
//  send.
//
//  One slice of `PrivateAPIClient`; the type, its transport and `perform` are in
//  `PrivateAPIClient.swift`, and every request and reply type in the contract.

import BBPrivateAPIContract
import Foundation

extension PrivateAPIClient: MessageSending {

  package func sendMessage(_ request: SendMessageRequest) async throws -> SentMessage {
    try await perform(request)
  }

  package func sendMultipart(_ request: SendMultipartRequest) async throws -> SentMessage {
    try await perform(request)
  }

  package func sendAppMessage(_ request: SendAppMessageRequest) async throws -> SentMessage {
    try await perform(request)
  }

  package func sendAttachment(_ request: SendAttachmentRequest) async throws -> SentMessage {
    // Checked here, because the helper reports a missing file as a generic failure. The
    // file is this server's to provide, so it is the staging error, never a refusal by
    // Messages, which never saw the request.
    guard FileManager.default.fileExists(atPath: request.filePath) else {
      throw AttachmentStagingError.missing
    }
    return try await perform(request)
  }

  package func react(_ request: ReactionRequest) async throws -> SentMessage {
    try await perform(request)
  }

  package func sendSticker(_ request: SendStickerRequest) async throws -> SentMessage {
    guard FileManager.default.fileExists(atPath: request.filePath) else {
      throw AttachmentStagingError.missing
    }
    return try await perform(request)
  }
}

extension PrivateAPIClient: PollControl {

  package func createPoll(_ request: PollCreateRequest) async throws -> SentMessage {
    try await perform(request)
  }

  package func updatePoll(_ request: PollUpdateRequest) async throws -> SentMessage {
    try await perform(request)
  }

  package func votePoll(_ request: PollVoteRequest) async throws -> SentMessage {
    try await perform(request)
  }
}

extension PrivateAPIClient: StickerLibrary {

  package func saveSticker(_ request: SaveStickerRequest) async throws -> SavedSticker {
    guard FileManager.default.fileExists(atPath: request.filePath) else {
      throw AttachmentStagingError.missing
    }
    return try await perform(request)
  }

  package func removeStickers(identifiers: [String]) async throws {
    guard !identifiers.isEmpty else { return }
    try await perform(MessagesHelper.RemoveStickers(identifiers: identifiers))
  }
}
