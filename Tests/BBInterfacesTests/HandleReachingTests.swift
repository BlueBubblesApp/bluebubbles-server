//  HandleReachingTests
//  Which service a chat is started on, over the committed fixture: row 1 is an iMessage chat
//  with one number, row 2 a group, row 3 an SMS chat with a second number.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBIMessage
import BBInterfaces
import BBPersistence
import BBPrivateAPIContract
import BBTestSupport
import Foundation
import Testing

@Suite("Which service reaches somebody", .removingChatDBCopies)
struct HandleReachingTests {

  private static let newNumber = "+12025550199"
  private static let otherNumber = "+12025550198"
  private static let email = "stranger@example.com"

  /// - Parameter onIMessage: who Apple says has iMessage. Nil fails every lookup.
  private func interface(
    onIMessage: Set<String>?, asked: Locked<[String]> = Locked([]),
    hosts: Set<HelperHost> = [.messages]
  ) async throws -> HandleInterface {
    let database = try ReadOnlyDatabase(path: try CommittedChatDB.copy().path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 14)
    var helper = FailingPrivateAPI(error: PrivateAPIError.rejectedByMessages(reason: "unused"))
    helper.connectedHosts = hosts
    helper.onIMessageAvailability = { address in
      asked.withLock { $0.append(address) }
      guard let onIMessage else { throw PrivateAPIError.timedOut(method: "IDS") }
      return onIMessage.contains(address)
    }
    return HandleInterface(
      chatDatabase: ChatDatabase(database: database, profile: profile), privateAPI: helper)
  }

  @Test("A chat that exists answers with its own service, and Apple is never asked")
  func existingChat() async throws {
    let asked = Locked<[String]>([])
    let handles = try await interface(onIMessage: [], asked: asked)
    #expect(try await handles.service(reaching: ["+12025550143"]) == .iMessage)
    #expect(try await handles.service(reaching: ["(202) 555-0144"]) == .sms)
    #expect(asked.value.isEmpty)
  }

  @Test("New people are looked up once each, and one without iMessage makes it SMS")
  func newPeople() async throws {
    let asked = Locked<[String]>([])
    let handles = try await interface(onIMessage: [Self.newNumber, Self.email], asked: asked)
    #expect(try await handles.service(reaching: [Self.newNumber]) == .iMessage)
    #expect(asked.value == [Self.newNumber])
    #expect(try await handles.service(reaching: [Self.newNumber, Self.email]) == .iMessage)
    #expect(try await handles.service(reaching: [Self.otherNumber]) == .sms)
    #expect(try await handles.service(reaching: [Self.newNumber, Self.otherNumber]) == .sms)
  }

  @Test("An email address without iMessage is refused, because nothing would deliver it")
  func unreachable() async throws {
    let handles = try await interface(onIMessage: [Self.newNumber])
    await #expect(throws: InterfaceError.self) {
      try await handles.service(reaching: [Self.email])
    }
    // A text cannot reach the email address in a group either.
    await #expect(throws: InterfaceError.self) {
      try await handles.service(reaching: [Self.otherNumber, Self.email])
    }
  }

  @Test("Not knowing goes ahead as iMessage")
  func unknown() async throws {
    let failing = try await interface(onIMessage: nil)
    #expect(try await failing.service(reaching: [Self.newNumber]) == .iMessage)

    let asked = Locked<[String]>([])
    let faceTimeOnly = try await interface(onIMessage: [], asked: asked, hosts: [.faceTime])
    #expect(try await faceTimeOnly.service(reaching: [Self.newNumber]) == .iMessage)
    #expect(asked.value.isEmpty)
  }
}
