//  ConversationPickerModelTests
//  The conversation picker both sheets share, through faked doors.
//
//  What is asserted: the read is two passes, conversations first and contact names after, so a
//  lookup that fails leaves a usable unlabeled list; a Mac with no conversations, a search that
//  matches nothing, a read in flight, a read that failed and no message database are five
//  different things on screen; and a selection survives the search that hid it.

import BBInterfaces
import BBTestCore
import Testing

@testable import BlueBubblesApp

@Suite("Conversation picker model")
@MainActor
struct ConversationPickerModelTests {

  private struct Refused: Error, CustomStringConvertible {
    var description: String { "The message database refused." }
  }

  private static let chats = [
    ChatInterface.ChatSummary(
      guid: "iMessage;-;+12025550143", displayName: nil, participants: ["+12025550143"]),
    ChatInterface.ChatSummary(
      guid: "iMessage;+;chat000000000000000001", displayName: "Book Club",
      participants: ["+12025550143", "someone@example.com"]),
  ]

  private func picker(
    chats: @escaping @MainActor () async throws -> [ChatInterface.ChatSummary]? = { Self.chats },
    names: @escaping @MainActor ([String]) async throws -> [String: String] = { _ in
      ["+12025550143": "Alex"]
    }
  ) -> ConversationPickerModel {
    ConversationPickerModel(doors: .init(chats: chats, contactNames: names))
  }

  @Test("Contact names are applied once the list is read")
  func labelsWithNames() async {
    let model = picker()
    await model.load()
    #expect(model.choices.map(\.label.name) == ["Alex", "Book Club"])
    #expect(model.contactNames == ["+12025550143": "Alex"])
    guard case .results(let rows) = model.content else {
      Issue.record("expected rows, got \(model.content)")
      return
    }
    #expect(rows.count == 2)
  }

  @Test("A name lookup that fails leaves the unlabeled list, not an error")
  func namesFail() async {
    let model = picker(names: { _ in throw Refused() })
    await model.load()
    #expect(model.choices.count == 2)
    #expect(model.choices.first?.label.name != "Alex")
    #expect(model.screen.problem == nil)
  }

  @Test("The names are asked for the participants of the conversations read")
  func asksForParticipants() async {
    var asked: [String] = []
    let model = picker(names: { addresses in
      asked = addresses
      return [:]
    })
    await model.load()
    #expect(Set(asked) == ["+12025550143", "someone@example.com"])
  }

  @Test("No conversations and no match are different answers")
  func emptyAgainstNoMatch() async {
    let empty = picker(chats: { [] })
    await empty.load()
    guard case .noConversations = empty.content else {
      Issue.record("expected no conversations, got \(empty.content)")
      return
    }

    let model = picker()
    await model.load()
    model.search = "  zebra "
    guard case .noMatch(let query) = model.content else {
      Issue.record("expected no match, got \(model.content)")
      return
    }
    #expect(query == "zebra")
  }

  @Test("A failed read says so, and is not an empty list")
  func failedRead() async {
    let model = picker(chats: { throw Refused() })
    await model.load()
    guard case .failed = model.content else {
      Issue.record("expected a failure, got \(model.content)")
      return
    }
  }

  @Test("No message database is waiting, not failed and not empty")
  func noDatabase() async {
    let model = picker(chats: { nil })
    await model.load()
    guard case .waitingForDatabase = model.content else {
      Issue.record("expected waiting, got \(model.content)")
      return
    }
  }

  @Test("Before the read lands, the picker says it is loading")
  func loading() async throws {
    let (held, release) = AsyncStream<Void>.makeStream()
    let model = picker(chats: {
      for await _ in held { break }
      return Self.chats
    })
    let load = Task { @MainActor in await model.load() }
    try await waitUntil("the read to start") {
      if case .loading = model.content { return true }
      return false
    }
    release.yield()
    await load.value
    guard case .results = model.content else {
      Issue.record("expected rows, got \(model.content)")
      return
    }
  }

  @Test("A selection is found across all conversations, whatever the search shows")
  func selectionOutlivesTheSearch() async {
    let model = picker()
    await model.load()
    model.search = "Book"
    #expect(model.filtered.map(\.guid) == ["iMessage;+;chat000000000000000001"])
    #expect(model.choice(for: "iMessage;-;+12025550143")?.label.name == "Alex")
    #expect(model.choice(for: "") == nil)
  }

  @Test("The arrow keys move through what the search admits")
  func arrowKeys() async {
    let model = picker()
    await model.load()
    #expect(model.selection(movedBy: 1, from: "") == "iMessage;-;+12025550143")
    #expect(
      model.selection(movedBy: 1, from: "iMessage;-;+12025550143")
        == "iMessage;+;chat000000000000000001")
    model.search = "Book"
    #expect(model.selection(movedBy: -1, from: "") == "iMessage;+;chat000000000000000001")
  }
}
