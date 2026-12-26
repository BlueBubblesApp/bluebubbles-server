//  MCPEventLog
//  What happened in the chats since the endpoint started, for `events/poll` to answer from.
//
//  **It keeps identifiers, never what a message says.** A poll reads the message through the
//  same data source a tool does, so the token's chats, the sanitizing and the read budget
//  apply to an event exactly as they do to a read, and a message edited or unsent before the
//  poll is reported as it now is.
//
//  **An assistant's own sends are left out, and each is followed to its end.** The assistant
//  that hears its own reply as a new message answers it, and then answers that. So a send runs
//  inside `following(_:_:)`, and how it ended decides what is left out:
//
//  - While it is under way, a message of this account's with the same words in that chat is
//    HELD. It may be the send's, which the bus can announce before Messages has answered, or
//    the person's own.
//  - It ended with the identifier Messages gave the message: that message is left out, and
//    anything else held is reported.
//  - It was refused: nothing went out, so everything held is reported and nothing is
//    remembered. A failed send cannot silence what the person writes next.
//  - Nobody can say, or Messages did not name the message: one message in each direction with
//    those words is left out, for a few minutes. This errs toward silence, because an
//    assistant that hears its own yes has approved its own request.
//
//  A message the server's scheduler holds is followed when the scheduler sends it, so one that
//  is canceled, edited or refused has nothing here to undo. One that Apple's Send Later holds is
//  sent by Apple with nobody to follow it, so it is known by its identifier from the start, and
//  its received copy is expected at the time it is due. A restart before then forgets it,
//  and moving it to another time in Messages leaves its received copy unrecognized.
//
//  **The received copy is matched by its words.** In the owner's chat with themself Messages
//  writes a second, received copy whose identifier nothing reports. After a send that may have
//  gone, one received copy with its words is left out. Only a digest of the words is held.
//
//  **Reactions and votes are followed the same way.** Their words are which reaction it is, not
//  the message it is on: Messages gives the two copies of a message to oneself different
//  identifiers, and matching the target would let the second copy through.
//
//  **A text to yourself is one event.** Messages may store a sent copy and a received copy a
//  few seconds apart. The second is dropped, unless it alone carries the attachment.
//
//  In memory and bounded. A restart starts a new epoch, and a cursor from another one is
//  answered from now with `truncated` set, which is what the protocol asks of a server that
//  cannot replay.

import BBCore
import BBInterfaces
import Foundation

/// A message that has just arrived, as the log judges it. Not stored: see the header.
package struct MCPArrival: Sendable, Equatable {
  package let kind: MCPEventKind
  package let messageID: String
  package let chatRow: Int64
  package let isFromMe: Bool
  /// Whether the chat is the account's chat with itself.
  package let isWithSelf: Bool
  /// What it says, or for a reaction which one it is.
  package let text: String?
  package let hasAttachments: Bool
  package let sentAt: Date

  package init(
    kind: MCPEventKind = .messageReceived, messageID: String, chatRow: Int64, isFromMe: Bool,
    isWithSelf: Bool, text: String?,
    hasAttachments: Bool, sentAt: Date
  ) {
    self.kind = kind
    self.messageID = messageID
    self.chatRow = chatRow
    self.isFromMe = isFromMe
    self.isWithSelf = isWithSelf
    self.text = text
    self.hasAttachments = hasAttachments
    self.sentAt = sentAt
  }
}

/// What an assistant is about to send, as its copies will read when they arrive.
package struct MCPExpectedSend: Sendable, Equatable {
  package let kind: MCPEventKind
  package let text: String
  /// The chat it goes to. Nil for the first message of a chat that has no row yet, whose
  /// copies are recognized in any chat.
  package let chatRow: Int64?
  /// When Messages will send it, for one it is offered to hold until then.
  package let dueAt: Date?

  package init(
    kind: MCPEventKind = .messageReceived, text: String, chatRow: Int64?, dueAt: Date? = nil
  ) {
    self.kind = kind
    self.text = text
    self.chatRow = chatRow
    self.dueAt = dueAt
  }
}

package actor MCPEventLog {

  struct Entry: Sendable, Equatable {
    let sequence: Int
    let kind: MCPEventKind
    let messageID: String
    let chatRow: Int64
    let isFromMe: Bool
    let isWithSelf: Bool
    let recordedAt: Date
  }

  /// What a poll reads: the entries after its cursor, oldest first.
  struct Slice: Sendable, Equatable {
    let entries: [Entry]
    /// Whether anything after the cursor is no longer held.
    let isTruncated: Bool
    /// The position a poll that reads all of it moves to.
    let head: Int
  }

  /// What the copies of a send are recognized by.
  private struct Trace {
    let digest: Int
    let chatRow: Int64?
    let begun: Date
    let dueAt: Date?

    func matches(_ arrival: MCPArrival, digest: Int) -> Bool {
      // Somebody else repeating the words is their own message.
      (arrival.isFromMe || arrival.isWithSelf) && self.digest == digest
        && (chatRow ?? arrival.chatRow) == arrival.chatRow
    }
  }

  /// How a send ended, as far as its copies are concerned.
  private enum Ending {
    /// Messages named the message.
    case identified(String)
    /// It went out, or may have, and nothing names it.
    case unidentified
    /// Nothing went out: it was refused, or the server's own scheduler holds it.
    case nothingSent

    init(_ sent: MCPSentMessage) {
      if sent.scheduler == .server {
        self = .nothingSent
      } else {
        self = sent.identifierFromMessages.map(Ending.identified) ?? .unidentified
      }
    }
  }

  /// Copies of a finished send that are still to come and that no identifier names.
  private struct Echo {
    let trace: Trace
    /// The message itself, where Messages named it. Kept here as well as in `judged`, which
    /// can turn over many times in the days before a Send Later message goes out.
    let messageID: String?
    let window: ClosedRange<Date>
    /// The directions still to come, by `isFromMe`.
    var awaited: Set<Bool>
  }

  private struct SelfCopy {
    let digest: Int
    let isFromMe: Bool
    let hasAttachments: Bool
    let sentAt: Date
  }

  /// Enough for a busy group's day, and small enough to forget about.
  package static let standardCapacity = 1_000
  /// How long after a send ends a copy that only its words can name is still recognized.
  /// Minutes, because Messages can write the received copy well after the sent one.
  static let echoWindow: TimeInterval = 180
  /// How long a copy is still waited for after its window, which is judged by the message's own
  /// date: a Mac that was asleep hears of it on waking.
  static let echoRetention: TimeInterval = 86_400
  static let selfCopyWindow: TimeInterval = 30

  private let capacity: Int
  private let clock: any BBClock
  private let epoch: String
  private var entries: [Entry] = []
  private var lastSequence = 0
  /// The newest entry dropped for room.
  private var evictedThrough = 0
  /// The sends under way.
  private var underWay: [Int: Trace] = [:]
  private var lastSend = 0
  /// Arrivals that may be a send's under way, waiting to hear how it ended.
  private var held: [MCPArrival] = []
  private var echoes: [Echo] = []
  private var selfCopies: [SelfCopy] = []
  /// Messages already judged, reported or not: a client's own send is announced twice.
  private var judged: [String] = []

  package init(
    capacity: Int = MCPEventLog.standardCapacity, clock: any BBClock = SystemClock()
  ) {
    self.capacity = max(1, capacity)
    self.clock = clock
    self.epoch = String(UInt32.random(in: .min ... .max), radix: 16)
  }

  // MARK: - Writing

  /// Makes a send, and keeps its copies out of the log by how it ended; see the header.
  ///
  /// The only way to announce a send, so none is left under way: what is held for one that
  /// never ended would never be reported.
  package nonisolated func following(
    _ send: MCPExpectedSend, _ operation: () async throws -> MCPSentMessage
  ) async throws -> MCPSentMessage {
    let number = await begin(send)
    do {
      let sent = try await operation()
      await end(number, as: Ending(sent))
      return sent
    } catch {
      await end(
        number, as: InterfaceError.leavesOutcomeUnknown(error) ? .unidentified : .nothingSent)
      throw error
    }
  }

  private func begin(_ send: MCPExpectedSend) -> Int {
    lastSend += 1
    underWay[lastSend] = Trace(
      digest: Self.digest(send.kind, send.text), chatRow: send.chatRow, begun: clock.now,
      dueAt: send.dueAt)
    return lastSend
  }

  private func end(_ number: Int, as ending: Ending) {
    guard let trace = underWay.removeValue(forKey: number) else { return }
    switch ending {
    case .identified(let messageID):
      // Accounted for here, whether it is held already or still to be announced.
      _ = isFirst(messageID)
      held.removeAll { $0.messageID == messageID }
      expectCopies(of: trace, named: messageID, [false])
    case .unidentified:
      expectCopies(of: trace, [true, false])
    case .nothingSent:
      break
    }
    // Judged again rather than reported: one may belong to another send still under way.
    let waiting = held
    held = []
    for arrival in waiting { judge(arrival) }
  }

  private func expectCopies(
    of trace: Trace, named messageID: String? = nil, _ directions: Set<Bool>
  ) {
    let now = clock.now
    echoes.removeAll { $0.window.upperBound.addingTimeInterval(Self.echoRetention) < now }
    // From a little before the send began: Messages can date a message earlier than the
    // moment it was asked for.
    echoes.append(
      Echo(
        trace: trace, messageID: messageID,
        window: (trace.dueAt ?? trace.begun).addingTimeInterval(
          -10)...(trace.dueAt ?? now)
          .addingTimeInterval(Self.echoWindow),
        awaited: directions))
    if echoes.count > capacity { echoes.removeFirst(echoes.count - capacity) }
  }

  /// Records an arrival, unless it is an assistant's own send, the second copy of a text to
  /// oneself, or a message already judged. One that may be a send's under way waits for it.
  package func record(_ arrival: MCPArrival) {
    guard isFirst(arrival.messageID),
      !echoes.contains(where: { $0.messageID == arrival.messageID })
    else { return }
    judge(arrival)
  }

  private func judge(_ arrival: MCPArrival) {
    let digest = Self.digest(arrival.kind, arrival.text ?? "")
    if underWay.values.contains(where: { $0.matches(arrival, digest: digest) }) {
      held.append(arrival)
      return
    }
    // Before the sends' copies: a copy that completes a text the owner wrote is that text's,
    // and taking it for the assistant's would leave the assistant's to be reported.
    if let first = takeFirstCopy(of: arrival, digest: digest) {
      if first.hasAttachments || !arrival.hasAttachments { return }
    } else if isEcho(arrival, digest: digest) {
      return
    } else if arrival.isWithSelf {
      selfCopies.append(
        SelfCopy(
          digest: digest, isFromMe: arrival.isFromMe, hasAttachments: arrival.hasAttachments,
          sentAt: arrival.sentAt))
    }
    append(arrival, as: arrival.kind)
  }

  /// Records that a message of this account's could not be delivered. An assistant's own is
  /// reported like any other: that it failed is what the assistant does not know. A reaction
  /// or a vote that failed is no message, and is not.
  package func recordFailure(_ arrival: MCPArrival) {
    guard arrival.kind == .messageReceived, arrival.isFromMe,
      isFirst("failed:" + arrival.messageID)
    else { return }
    append(arrival, as: .messageFailed)
  }

  private func isFirst(_ key: String) -> Bool {
    guard !judged.contains(key) else { return false }
    judged.append(key)
    if judged.count > capacity { judged.removeFirst(judged.count - capacity) }
    return true
  }

  private func append(_ arrival: MCPArrival, as kind: MCPEventKind) {
    lastSequence += 1
    entries.append(
      Entry(
        sequence: lastSequence, kind: kind, messageID: arrival.messageID, chatRow: arrival.chatRow,
        isFromMe: arrival.isFromMe, isWithSelf: arrival.isWithSelf, recordedAt: clock.now))
    if entries.count > capacity {
      let dropped = entries.count - capacity
      evictedThrough = entries[dropped - 1].sequence
      entries.removeFirst(dropped)
    }
  }

  private func isEcho(_ arrival: MCPArrival, digest: Int) -> Bool {
    guard
      let index = echoes.firstIndex(where: {
        $0.trace.matches(arrival, digest: digest) && $0.window.contains(arrival.sentAt)
          && $0.awaited.contains(arrival.isFromMe)
      })
    else { return false }
    echoes[index].awaited.remove(arrival.isFromMe)
    return true
  }

  /// The copy already reported of the text to oneself that `arrival` is the other copy of,
  /// if there is one.
  private func takeFirstCopy(of arrival: MCPArrival, digest: Int) -> SelfCopy? {
    guard arrival.isWithSelf else { return nil }
    selfCopies.removeAll {
      arrival.sentAt.timeIntervalSince($0.sentAt) > Self.selfCopyWindow * 2
    }
    return selfCopies.firstIndex {
      $0.digest == digest && $0.isFromMe != arrival.isFromMe
        && abs($0.sentAt.timeIntervalSince(arrival.sentAt)) <= Self.selfCopyWindow
    }.map { selfCopies.remove(at: $0) }
  }

  /// Per process, which is as long as the log lives. The placeholder Messages leaves where an
  /// attachment sits is not part of what was written.
  private static func digest(_ kind: MCPEventKind, _ text: String) -> Int {
    var hasher = Hasher()
    hasher.combine(kind)
    hasher.combine(
      text.replacingOccurrences(of: "\u{FFFC}", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines))
    return hasher.finalize()
  }

  // MARK: - Reading

  /// The entries after `cursor`, or none and the current position for no cursor, or one
  /// this log did not issue.
  func slice(after cursor: String?) -> Slice {
    guard let cursor else { return Slice(entries: [], isTruncated: false, head: lastSequence) }
    guard let position = position(of: cursor) else {
      return Slice(entries: [], isTruncated: true, head: lastSequence)
    }
    return Slice(
      entries: entries.filter { $0.sequence > position },
      isTruncated: position < evictedThrough, head: lastSequence)
  }

  nonisolated func cursor(at sequence: Int) -> String { "\(epoch).\(sequence)" }

  private func position(of cursor: String) -> Int? {
    let parts = cursor.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 2, parts[0] == epoch, let sequence = Int(parts[1]),
      (0...lastSequence).contains(sequence)
    else { return nil }
    return sequence
  }
}
