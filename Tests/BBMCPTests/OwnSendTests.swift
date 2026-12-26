//  OwnSendTests
//  What the event log makes of an assistant's own sends, by how each one ended.
//
//  Both ways of being wrong are silent. An assistant that hears its own message answers itself,
//  or takes its own yes for the owner's; one that misses the owner's message leaves them waiting
//  on an answer that never comes. A send that fails is where a log that only guesses gets the
//  second one wrong.

import BBCore
import BBInterfaces
import Foundation
import Testing

@testable import BBMCP

@Suite("An assistant's own sends in the event log")
struct OwnSendTests {

  private static let chat: Int64 = 1
  private static let otherChat: Int64 = 2

  private let clock = ManualClock()
  private let log: MCPEventLog

  init() {
    log = MCPEventLog(clock: clock)
  }

  private func arrive(
    _ id: String, _ text: String = "yes", kind: MCPEventKind = .messageReceived,
    in chat: Int64 = OwnSendTests.chat, fromMe: Bool = true, withSelf: Bool = true
  ) async {
    await log.record(
      MCPArrival(
        kind: kind, messageID: id, chatRow: chat, isFromMe: fromMe, isWithSelf: withSelf,
        text: text, hasAttachments: false, sentAt: clock.now))
  }

  /// A send that ends as `ending` says, with `during` happening while it is under way.
  private func send(
    _ expected: MCPExpectedSend = MCPExpectedSend(text: "yes", chatRow: OwnSendTests.chat),
    ending: Result<MCPSentMessage, any Error> = .success(named("sent")),
    during: () async -> Void = {}
  ) async {
    do {
      _ = try await log.following(expected) {
        await during()
        return try ending.get()
      }
    } catch {
      // The log passes on what the send threw, and `errorPassesThrough` checks that it does.
    }
  }

  private static func named(_ id: String) -> MCPSentMessage {
    MCPSentMessage(id: id, sentAt: nil, isNamedByMessages: true)
  }

  private var reported: [String] {
    get async { await log.slice(after: log.cursor(at: 0)).entries.map(\.messageID) }
  }

  // MARK: - Messages named the message

  @Test("Only the message Messages named is left out, whenever it is announced")
  func namedMessage() async {
    await send {
      await arrive("typed-during")
      await arrive("sent")
    }
    await arrive("typed-after")
    #expect(await reported == ["typed-during", "typed-after"])

    await send(ending: .success(Self.named("late")))
    await arrive("late")
    #expect(await reported == ["typed-during", "typed-after"])
  }

  @Test("The received copy in the owner's own chat is left out once, either side of the end")
  func receivedCopy() async {
    await send {
      await arrive("sent")
      await arrive("copy", fromMe: false)
    }
    #expect(await reported.isEmpty)

    await send(ending: .success(Self.named("sent-2")))
    clock.advance(by: 60)
    await arrive("copy-2", fromMe: false)
    #expect(await reported.isEmpty)
    // Both copies of what the owner then writes: one event.
    await arrive("typed")
    await arrive("typed-copy", fromMe: false)
    #expect(await reported == ["typed"])
  }

  @Test("The owner's own words, written around a send of the same ones, are one event")
  func interleavedWithTheOwners() async {
    await arrive("typed")
    await send { await arrive("sent") }
    // Which of the two each received copy belongs to does not matter; neither is news.
    await arrive("copy-a", fromMe: false)
    await arrive("copy-b", fromMe: false)
    #expect(await reported == ["typed"])
  }

  // MARK: - Nothing went out

  @Test("After a refused send, the same words from the owner are heard")
  func refused() async {
    await send(ending: .failure(InterfaceError.messagesFailed("no"))) {
      await arrive("typed-during")
      #expect(await reported.isEmpty, "reported before the send's outcome was known")
    }
    #expect(await reported == ["typed-during"])
    clock.advance(by: 40)
    await arrive("typed-after")
    #expect(await reported == ["typed-during", "typed-after"])
  }

  // MARK: - Nobody can say

  @Test(
    "A send that may have gone, or that Messages did not name, is known by its words, once",
    arguments: [
      .success(MCPSentMessage(id: "found-by-its-words", sentAt: nil)),
      .success(MCPSentMessage(id: nil, sentAt: nil)),
      .failure(InterfaceError.messagesUnconfirmed("no answer")), .failure(CancellationError()),
      .failure(TimedOut()),
    ] as [Result<MCPSentMessage, any Error>])
  func unidentified(_ ending: Result<MCPSentMessage, any Error>) async {
    for isDuring in [true, false] {
      let ids = isDuring ? ["a", "a-copy"] : ["b", "b-copy"]
      let copies = {
        await arrive(ids[0])
        await arrive(ids[1], fromMe: false)
      }
      await send(ending: ending) { if isDuring { await copies() } }
      if !isDuring { await copies() }
      #expect(await reported.isEmpty)
    }
    await arrive("typed")
    #expect(await reported == ["typed"])
  }

  @Test("What was never seen to arrive stops being looked for after a few minutes")
  func windowCloses() async {
    await send(ending: .failure(TimedOut()))
    clock.advance(by: MCPEventLog.echoWindow + 1)
    await arrive("typed")
    #expect(await reported == ["typed"])
  }

  /// The search for a message by its words can find the owner's, sent a moment before.
  @Test("An identifier Messages did not give is not trusted over the words")
  func foundIdentifierIsNotTrusted() async {
    await arrive("typed", withSelf: false)
    await send(ending: .success(MCPSentMessage(id: "typed", sentAt: nil)))
    await arrive("sent", withSelf: false)
    #expect(await reported == ["typed"])
  }

  // MARK: - Scheduled

  /// Apple sends it, days later and with nobody here to follow it.
  @Test("What Send Later holds is not heard when it goes out, and the owner is until then")
  func heldBySendLater() async {
    let due = clock.now.addingTimeInterval(7 * 86_400)
    await send(
      MCPExpectedSend(text: "yes", chatRow: Self.chat, dueAt: due),
      ending: .success(
        MCPSentMessage(
          id: "later", sentAt: nil, scheduledFor: due, scheduler: .sendLater,
          isNamedByMessages: true)))
    await arrive("typed")
    await arrive("typed-copy", fromMe: false)
    #expect(await reported == ["typed"])

    // Enough traffic in between that the log has forgotten every message it judged then.
    for number in 0...MCPEventLog.standardCapacity {
      await arrive("other-\(number)", "no", withSelf: false)
    }
    clock.advance(by: 7 * 86_400)
    await arrive("later")
    await arrive("later-copy", fromMe: false)
    await arrive("typed-then")
    let heard = await reported
    #expect(!heard.contains("later") && !heard.contains("later-copy"))
    #expect(heard.last == "typed-then")
  }

  @Test("What the server's scheduler holds has not been sent, so nothing is left out")
  func heldByTheServer() async {
    let due = clock.now.addingTimeInterval(60)
    await send(
      MCPExpectedSend(text: "yes", chatRow: Self.chat, dueAt: due),
      ending: .success(
        MCPSentMessage(id: "7", sentAt: nil, scheduledFor: due, scheduler: .server)))
    clock.advance(by: 60)
    await arrive("typed")
    #expect(await reported == ["typed"])
  }

  // MARK: - What a send holds back

  @Test("Another chat, other words, another kind and other people are not held")
  func holdsOnlyItsOwn() async {
    await send {
      await arrive("elsewhere", in: Self.otherChat)
      await arrive("other-words", "no")
      await arrive("reaction", kind: .reactionAdded)
      await arrive("theirs", fromMe: false, withSelf: false)
      #expect(await reported == ["elsewhere", "other-words", "reaction", "theirs"])
    }
  }

  @Test("Two sends of the same words each account for their own message")
  func concurrent() async {
    await send(ending: .success(Self.named("outer"))) {
      await send(ending: .success(Self.named("inner"))) {
        await arrive("inner")
        await arrive("outer")
        await arrive("typed")
      }
      #expect(await reported.isEmpty, "the owner's is still in question")
    }
    #expect(await reported == ["typed"])
  }

  @Test("A first message to a chat with no row yet is recognized wherever it lands")
  func newChat() async {
    await send(
      MCPExpectedSend(text: "yes", chatRow: nil),
      ending: .success(MCPSentMessage(id: "first", sentAt: nil))
    ) { await arrive("first", in: 99, withSelf: false) }
    #expect(await reported.isEmpty)
  }

  /// The failure this guards costs most here: a person's thumbs up is a yes.
  @Test("An assistant's reaction is never the owner's, and the owner's is heard beside it")
  func reactions() async {
    let expected = MCPExpectedSend(kind: .reactionAdded, text: "like", chatRow: Self.chat)
    await send(expected) {
      await arrive("sent", "like", kind: .reactionAdded)
      await arrive("copy", "like", kind: .reactionAdded, fromMe: false)
    }
    #expect(await reported.isEmpty, "the assistant could approve its own request")
    await send(expected, ending: .success(Self.named("sent-2"))) {
      await arrive("owners", "like", kind: .reactionAdded)
    }
    #expect(await reported == ["owners"])
  }

  @Test("What the send answered or threw is passed on")
  func errorPassesThrough() async throws {
    let expected = MCPExpectedSend(text: "yes", chatRow: Self.chat)
    #expect(try await log.following(expected) { Self.named("sent") } == Self.named("sent"))
    await #expect(throws: InterfaceError.messagesFailed("no")) {
      try await log.following(expected) { throw InterfaceError.messagesFailed("no") }
    }
  }
}
