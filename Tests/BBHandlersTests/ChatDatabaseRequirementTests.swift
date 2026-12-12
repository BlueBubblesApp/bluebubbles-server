//  ChatDatabaseRequirementTests
//  A route that reads `chat.db` declares it, and its refusal is the frozen v1 envelope.
//
//  The 503 for an unreadable database is decided once, not in every handler: the route table
//  declares `.chatDatabase`, `ChatDatabaseStage` refuses, and the refusal is
//  `InterfaceError.unavailable`. A client reads the status and `error.type`, and a person
//  reads the sentence, so the envelope is held byte for byte.

import BBCore
import BBInterfaces
import Foundation
import Logging
import Testing

@testable import BBHTTPAPI
@testable import BBHandlers

@Suite("Chat database requirement")
struct ChatDatabaseRequirementTests {

  /// A server whose message database cannot be read.
  private struct Unreadable: InterfaceProviding {
    func interfaces() async -> ServerInterfaces? { nil }
  }

  @Test("The refusal renders exactly as the container's ServiceUnavailable did")
  func refusalIsUnchangedOnTheWire() async throws {
    let logger = Logger(label: "test.chat-database")
    let thrown = await #expect(throws: InterfaceError.self) {
      _ = try await Unreadable().requireInterfaces()
    }
    let refusal = try #require(thrown)
    #expect(refusal == .unavailable(InterfaceError.chatDatabaseUnreadable))

    let ours = ErrorRenderer.render(refusal, logger: logger)
    let before = ErrorRenderer.render(
      ServiceUnavailable(
        "the iMessage database is not readable; grant this server Full Disk Access"),
      logger: logger)
    #expect(ours.status == 503)
    #expect(ours.status == before.status)
    #expect(
      try JSONValue.parse(try ours.envelope.encoded())
        == JSONValue.parse(try before.envelope.encoded()))
  }

  @Test("The stage refuses only a route that declares the requirement")
  func stageReadsTheDeclaration() async throws {
    let stage = ChatDatabaseStage.reading(Unreadable())
    await #expect(throws: InterfaceError.unavailable(InterfaceError.chatDatabaseUnreadable)) {
      try await stage.check([.privateAPI, .chatDatabase])
    }
    try await stage.check([.privateAPI])
  }

  @Test("A handler handed the interfaces on a route that declares nothing is reported")
  func undeclaredHandlerIsReported() {
    var registry = HandlerRegistry()
    registry.register(.messageQuery, reading: Unreadable()) { _, _ in .data(nil) }
    registry.register(.messageFind) { _ in .data(nil) }

    let undeclared = RouteGroup(
      "Test", prefix: "message",
      routes: [.init(.post, "query", .messageQuery), .init(.get, ":guid", .messageFind)])
    #expect(registry.undeclaredRequirements(for: [undeclared]) == [.messageQuery])

    let declared = RouteGroup(
      "Test", prefix: "message", requires: .chatDatabase,
      routes: [.init(.post, "query", .messageQuery)])
    #expect(registry.undeclaredRequirements(for: [declared]).isEmpty)
  }
}
