//  ChatMessageReaderTests
//  The chat interface reads messages through one held message interface, not one per call.
//
//  A `MessageReader` carries the attachment-metadata cache, and `ChatInterface` built a
//  fresh one for every chat-scoped read and every create, so each started with that cache
//  empty. The reader is held now, and the composition root hands it the bundle's own.

import BBTestSupport
import Testing

@testable import BBInterfaces

@Suite("Chat interface message reader")
struct ChatMessageReaderTests {

  @Test("A message interface handed in is the one the chat interface reads through")
  func sharesTheGivenReader() throws {
    let repository = try InterfaceFixtures.chatDatabase()
    let message = MessageInterfaces(
      subscription: .unenforced, chatDatabase: repository, serializer: InterfaceFixtures.serializer,
      staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender)
    let chat = ChatInterface(
      subscription: .unenforced, chatDatabase: repository, serializer: InterfaceFixtures.serializer,
      messages: message.reader,
      appleScript: InterfaceFixtures.noSender)
    let sharesMetadata =
      chat.messageReader.attachmentMetadata === message.reader.attachmentMetadata
    #expect(sharesMetadata)
  }
}
