//  MCPSendGate
//  The rules a send must pass, in one place and in one order, and the send itself.
//
//  Sending is the one thing an assistant does that reaches other people and cannot be taken
//  back, and what it sends can be steered by a message it read. So no tool sends on its own:
//  each hands the gate a chat and its content, and the gate decides. The order is fixed,
//  because the first rule that refuses is the one the caller is told and the one recorded:
//
//  A scheduled message is a send here: `schedule_message` meets every rule below when it is
//  queued, and spends the rate limit then, because that is when the decision is made.
//  Spent when it goes out instead, a model could queue any number of future sends inside
//  one hour's budget.
//
//  1. **The Allow Sending switch.** Off, no token sends, whatever it was granted. Asked on
//     every call (the tool's `admission`), ahead of the grant.
//  2. **The token's grant**, send or chats, which the endpoint checks for every tool.
//  3. **Where the request came from.** A caller from beyond the local network may send only
//     to chats on its token's allowlist, and with no allowlist may not send at all: a token
//     that leaked can then reach only the conversations its owner chose.
//  4. **The allowlist**, whenever the token has one, wherever the caller is.
//  5. **The chat exists.** A send names a chat a read returned; `start` alone creates one.
//  6. **The content**: what the tool itself bounds (length, a known reaction, a message that
//     is in that chat, a time inside the scheduling window).
//  7. **The rate limit** (`MCPSendLimiter`), except for what takes a send back: unsending,
//     and canceling a scheduled message, and for what nobody else sees, such as pinning a
//     chat (`Request.isMetered`).
//
//  **What names no chat goes through `start`**: a chat that does not exist yet, and a FaceTime
//  link. Rules 4 and 5 have no chat to be asked about, so a token with a list of chats may not
//  start one: the list is the person's answer to who it may reach, and a new chat is not on it.
//
//  A token with an allowlist that names a chat it may not send to is told only that: the
//  allowlist is judged before existence, so such a token cannot learn which chats exist.
//
//  **A repeat is answered once rules 1 to 5 pass, and is not a send.** A client that timed
//  out waiting retries the same call, and the visible failure is the message arriving twice.
//  A call that carries a `client_request_id` this token used in the last ten minutes gets
//  the first call's result back and nothing is sent, so it draws on no budget and is not
//  held to the gap. It is judged ahead of rules 6 and 7 because either would refuse a retry
//  of something already done: by then a scheduled time is too near, a file has been cleared
//  away, and the first send is a moment ago. A client reads that refusal as a failed send
//  and sends again under a new identifier. So a retry is recognized by the arguments of the
//  call, which it repeats, and never by what the content rules make of them.
//
//  **An outcome nobody knows keeps its identifier.** A send refused before it went out gives
//  its identifier up, and the retry is a new send. One that timed out inside Messages, or
//  whose caller went away, may have been sent: its retry is told so and sends nothing
//  (`InterfaceError.leavesOutcomeUnknown(_:)`).
//
//  Two chat identifiers name one chat when they resolve to one row (`MCPChatReference`).
//  Resolution is the interfaces', by the chat match plan, so an allowlist entry that names a
//  service admits only that service's conversation, and no identifier is compared here.
//
//  The gate reads no setting and no token row. What the operator chose reaches it through
//  `MCPSendControls`, closures the service fills from its own scope.

import BBCore
import BBInterfaces
import Foundation

/// The chats a token may send to.
package enum MCPChatAllowlist: Sendable, Equatable {
  /// The token carries no allowlist.
  case unrestricted
  /// Only these chats. An empty list allows none.
  case chats([String])
}

/// A send the rules refused, as the audit log may know it: which tool, which token and
/// which rule. Never the chat or the content.
package struct MCPSendRefusal: Sendable, Equatable {
  package let tool: String
  package let clientID: String
  package let reason: MCPToolFailure.Denial

  package init(tool: String, clientID: String, reason: MCPToolFailure.Denial) {
    self.tool = tool
    self.clientID = clientID
    self.reason = reason
  }
}

/// A send that went out, or was scheduled, for the notification on the Mac.
package struct MCPSendNotice: Sendable, Equatable {
  package let tool: String
  package let clientID: String
  /// What a person would call the chat. For the screen only; see `MCPChatReference.name`.
  /// Nil for what is in no chat.
  package let chatName: String?
  /// When a scheduled message is due, and what holds it. Nil for a send made now.
  package let scheduledFor: Date?
  package let scheduler: MCPScheduler?
  package let repeats: ScheduleInterface.Repeats?

  package init(
    tool: String, clientID: String, chatName: String?, scheduledFor: Date? = nil,
    scheduler: MCPScheduler? = nil, repeats: ScheduleInterface.Repeats? = nil
  ) {
    self.repeats = repeats
    self.scheduler = scheduler
    self.tool = tool
    self.clientID = clientID
    self.chatName = chatName
    self.scheduledFor = scheduledFor
  }
}

/// What the operator chose, asked when a send needs it so a change is in force on the next
/// call.
package struct MCPSendControls: Sendable {
  package typealias Sending =
    @Sendable (
      _ expected: MCPExpectedSend, _ send: @Sendable () async throws -> MCPSentMessage
    ) async throws -> MCPSentMessage

  package var isSendingAllowed: @Sendable () async -> Bool
  /// The most sends one token may make in an hour.
  package var sendsPerHour: @Sendable () async -> Int
  /// The allowlist of the token with this row id. A token that cannot be read answers an
  /// empty list, never `unrestricted`: the unreadable case must not be the wider one.
  package var allowlist: @Sendable (_ clientID: String) async -> MCPChatAllowlist
  /// Told of every refusal, inside the caller's `AuditContext`.
  package var refused: @Sendable (MCPSendRefusal) async -> Void
  /// Makes a send that puts something in a chat, so the event log can follow it to its end
  /// (`MCPEventLog.following(_:_:)`).
  package var sending: Sending
  /// Told of every send that went out, and every message scheduled.
  package var sent: @Sendable (MCPSendNotice) async -> Void

  package init(
    isSendingAllowed: @escaping @Sendable () async -> Bool,
    sendsPerHour: @escaping @Sendable () async -> Int = { MCPSendLimiter.standardLimit },
    allowlist: @escaping @Sendable (_ clientID: String) async -> MCPChatAllowlist,
    refused: @escaping @Sendable (MCPSendRefusal) async -> Void = { _ in },
    sending: @escaping Sending = { try await $1() },
    sent: @escaping @Sendable (MCPSendNotice) async -> Void = { _ in }
  ) {
    self.isSendingAllowed = isSendingAllowed
    self.sendsPerHour = sendsPerHour
    self.allowlist = allowlist
    self.refused = refused
    self.sending = sending
    self.sent = sent
  }

  /// Sending switched off, which is what an endpoint given no controls has.
  package static let off = MCPSendControls(
    isSendingAllowed: { false }, allowlist: { _ in .chats([]) })
}

// MARK: - The rate limit

/// How often one token may send: a number per rolling hour, and a gap between sends.
///
/// The hour bounds what a steered assistant can do before somebody notices; the gap stops a
/// burst inside it, which is what an abuse filter on the sending account reacts to. A send
/// is counted when it is let through, whether or not Messages then accepts it: a failure can
/// still have reached somebody, and attempts are what the limit is for.
///
/// Time is an injected `BBClock`, read when asked, so there is no timer to own. State is
/// per token and is dropped once a token's hour has emptied.
package actor MCPSendLimiter {

  /// What a token may send in an hour when the operator has not said.
  package static let standardLimit = 20
  /// What the operator may choose.
  package static let limitRange = 1...120
  /// The least time between two sends by one token.
  package static let minimumGap: TimeInterval = 3
  package static let window: TimeInterval = 3_600

  package enum Decision: Sendable, Equatable {
    case granted
    /// Inside the gap after the last send.
    case tooSoon(retryAfter: TimeInterval)
    /// The hour's sends are used.
    case spent(retryAfter: TimeInterval)
  }

  private let clock: any BBClock
  private var sends: [String: [Date]] = [:]

  package init(clock: any BBClock = SystemClock()) {
    self.clock = clock
  }

  /// The hourly limit a stored field value means: the number, held to `limitRange`, or the
  /// standard one for a value that is empty or is not a number.
  package static func limit(stored: String) -> Int {
    limit(Int(stored.trimmingCharacters(in: .whitespaces)))
  }

  /// The hourly limit a field already read as a number means: nil is the standard one.
  package static func limit(_ value: Int?) -> Int {
    guard let value else { return standardLimit }
    return min(max(value, limitRange.lowerBound), limitRange.upperBound)
  }

  /// How many sends `clientID` has left in the current hour under `limit`.
  package func remaining(for clientID: String, limit: Int) -> Int {
    max(0, limit - live(clientID).count)
  }

  /// Counts one send for `clientID` if it may make one now.
  package func reserve(for clientID: String, limit: Int) -> Decision {
    let recent = live(clientID)
    let now = clock.now
    if let last = recent.last {
      let since = now.timeIntervalSince(last)
      if since < Self.minimumGap { return .tooSoon(retryAfter: Self.minimumGap - since) }
    }
    if recent.count >= limit, let oldest = recent.first {
      return .spent(retryAfter: max(0, Self.window - now.timeIntervalSince(oldest)))
    }
    sends[clientID, default: []].append(now)
    return .granted
  }

  /// The client's sends still inside the hour, oldest first.
  private func live(_ clientID: String) -> [Date] {
    guard let all = sends[clientID] else { return [] }
    let horizon = clock.now.addingTimeInterval(-Self.window)
    let live = all.filter { $0 > horizon }
    sends[clientID] = live.isEmpty ? nil : live
    return live
  }
}

// MARK: - Repeats

/// What each `client_request_id` produced, for ten minutes, so a retry is answered with the
/// first result.
///
/// Keyed by token and identifier: one assistant's identifier says nothing about another's.
/// A claim is made BEFORE the send and settled after it, so a retry that arrives while the
/// first call is still inside Messages finds the claim and is not sent beside it. What was
/// asked is kept only as a hash, to tell a retry from an identifier reused for something else.
actor MCPSendReplays {

  static let window: TimeInterval = 600
  static let maximumEntries = 1024

  enum Claim: Equatable {
    /// Nothing is held for this identifier; it is now claimed for the caller.
    case fresh
    /// The first call has not finished.
    case inFlight
    case finished(MCPSentMessage)
    /// The first call ended without anybody learning whether it was sent.
    case unconfirmed
    /// The identifier was used for a different send.
    case differentContent
  }

  private struct Key: Hashable {
    let clientID: String
    let requestID: String
  }

  private struct Entry {
    let at: Date
    let content: Int
    /// What a repeat of the call is told.
    var answer: Claim
  }

  private let clock: any BBClock
  private var entries: [Key: Entry] = [:]

  init(clock: any BBClock) {
    self.clock = clock
  }

  func claim(clientID: String, requestID: String, content: Int) -> Claim {
    let now = clock.now
    entries = entries.filter { now.timeIntervalSince($0.value.at) < Self.window }
    let key = Key(clientID: clientID, requestID: requestID)
    guard let entry = entries[key] else {
      if entries.count >= Self.maximumEntries,
        let oldest = entries.min(by: { $0.value.at < $1.value.at })?.key
      {
        entries.removeValue(forKey: oldest)
      }
      entries[key] = Entry(at: now, content: content, answer: .inFlight)
      return .fresh
    }
    guard entry.content == content else { return .differentContent }
    return entry.answer
  }

  /// Records how the claimed call ended, which is what a repeat of it is told. Nil gives the
  /// claim up, for a call that was refused and sent nothing, so the caller may try again.
  func settle(clientID: String, requestID: String, as answer: Claim?) {
    let key = Key(clientID: clientID, requestID: requestID)
    guard let answer else {
      entries[key] = nil
      return
    }
    entries[key]?.answer = answer
  }
}

// MARK: - The gate

package struct MCPSendGate: Sendable {

  /// What a tool hands the gate once it has read its arguments.
  package struct Request<Content: Sendable>: Sendable {
    package let tool: String
    package let chatID: String
    /// The call as it was made: its `client_request_id`, and what a retry is recognized by.
    package let arguments: MCPArguments
    /// Checks and returns what is to be sent, once the chat is known. A refusal it throws
    /// is recorded as the content being refused.
    package let content: @Sendable (MCPChatReference) async throws -> Content
    package let send: @Sendable (Content, any MCPSendTarget) async throws -> MCPSentMessage
    /// What this send puts in the chat, for the event log to recognize. Nil for what is no
    /// event, such as an edit, and for a message only scheduled, which has not been sent.
    package var expected: @Sendable (Content, MCPChatReference) -> MCPExpectedSend? = { _, _ in
      nil
    }
    /// Whether it is counted by the rate limit and held to the gap. False for what takes
    /// something back or stops a send, which waiting can only make impossible, and for what
    /// reaches nobody.
    package var isMetered = true
    /// Whether it raises the notification. False for what the person sees at once in the
    /// chat list and would otherwise be told of once per chat, such as marking ten read.
    package var isAnnounced = true
  }

  /// Something that names no existing chat; see the header.
  package struct Start<Content: Sendable>: Sendable {
    package let tool: String
    package let arguments: MCPArguments
    /// Whether it makes a chat, which a token with a list of chats may not.
    package let makesChat: Bool
    package let content: @Sendable () async throws -> Content
    package let send: @Sendable (Content, any MCPSendTarget) async throws -> MCPSentMessage
    package var expected: @Sendable (Content) -> MCPExpectedSend? = { _ in nil }
    /// What to call the new chat when it cannot be read back.
    package var chatName: @Sendable (Content) -> String? = { _ in nil }
  }

  /// A send whose place and content have been admitted, with only the rate limit left to
  /// judge.
  private struct Admitted: Sendable {
    let tool: String
    let isMetered: Bool
    let isAnnounced: Bool
    let expected: MCPExpectedSend?
    let send: @Sendable () async throws -> MCPSentMessage
    let chatName: @Sendable (MCPSentMessage) async -> String?
  }

  package struct Outcome: Sendable, Equatable {
    package let message: MCPSentMessage
    /// True when this call sent nothing and is the result of an earlier one.
    package let isRepeat: Bool
  }

  let target: any MCPSendTarget
  /// What a scheduled message's time is judged against, and the limit and repeat window are
  /// measured on.
  let clock: any BBClock
  private let controls: MCPSendControls
  private let limiter: MCPSendLimiter
  private let replays: MCPSendReplays

  /// - Parameter clock: what the limit and the repeat window are measured on. The gate keeps
  ///   both for as long as it lives, so build one per endpoint.
  package init(
    target: any MCPSendTarget, controls: MCPSendControls, clock: any BBClock = SystemClock()
  ) {
    self.target = target
    self.clock = clock
    self.controls = controls
    self.limiter = MCPSendLimiter(clock: clock)
    self.replays = MCPSendReplays(clock: clock)
  }

  /// A gate that lets nothing through.
  static func closed(clock: any BBClock) -> MCPSendGate {
    MCPSendGate(target: NoSendTarget(), controls: .off, clock: clock)
  }

  package func isSendingAllowed() async -> Bool { await controls.isSendingAllowed() }

  /// The switch's refusal, or nil while sending is allowed.
  func admission() async -> MCPToolFailure? {
    guard await controls.isSendingAllowed() else {
      return MCPToolFailure(
        "Sending is switched off on this server, so no access token can send or schedule a "
          + "message or a reaction. The person who runs the server can turn on Allow Sending on "
          + "the Agent & MCP page in the server app.",
        denial: .sendingDisabled)
    }
    return nil
  }

  /// What `caller` may still send this hour: nothing while sending is off or the token
  /// lacks the grant.
  package func budget(for caller: MCPCaller) async -> (perHour: Int, remaining: Int) {
    let limit = await controls.sendsPerHour()
    guard caller.grants.contains(where: \.changesMessages), await controls.isSendingAllowed() else {
      return (limit, 0)
    }
    return (limit, await limiter.remaining(for: caller.clientID, limit: limit))
  }

  func recordRefusal(tool: String, caller: MCPCaller, reason: MCPToolFailure.Denial) async {
    await controls.refused(MCPSendRefusal(tool: tool, clientID: caller.clientID, reason: reason))
  }

  /// Sends, if every rule in the header allows it.
  ///
  /// - Throws: `MCPToolFailure` carrying the rule that refused, or whatever the send threw.
  package func perform<Content: Sendable>(
    _ request: Request<Content>, caller: MCPCaller
  ) async throws -> Outcome {
    // The switch again, though the endpoint asked first: this is the door, and a tool
    // reached any other way must still meet it.
    if let refusal = await admission() { throw refusal }
    let chat = try await admit(chatID: request.chatID, caller: caller)
    return try await once(request.tool, request.arguments, caller: caller) {
      let content = try await Self.reading { try await request.content(chat) }
      return Admitted(
        tool: request.tool, isMetered: request.isMetered, isAnnounced: request.isAnnounced,
        expected: request.expected(content, chat),
        send: { [target] in try await request.send(content, target) },
        chatName: { _ in chat.name })
    }
  }

  /// Does something that names no existing chat, if the rules allow it.
  ///
  /// - Throws: as `perform` does.
  package func start<Content: Sendable>(
    _ start: Start<Content>, caller: MCPCaller
  ) async throws -> Outcome {
    if let refusal = await admission() { throw refusal }
    let allowlist = await controls.allowlist(caller.clientID)
    try requireReach(caller, allowlist: allowlist)
    if start.makesChat, allowlist != .unrestricted {
      throw MCPToolFailure(
        "This access token may use only the chats chosen for it, so it cannot start a new one. "
          + "The person who runs the server can change that with Edit, beside the token on the "
          + "Agent & MCP page in the server app.",
        denial: .chatNotAllowed)
    }
    return try await once(start.tool, start.arguments, caller: caller) {
      let content = try await Self.reading { try await start.content() }
      return Admitted(
        tool: start.tool, isMetered: true, isAnnounced: true, expected: start.expected(content),
        send: { [target] in try await start.send(content, target) },
        chatName: { [target] sent in
          // The people's names, from the chat that now exists. A courtesy: the chat was made
          // whether or not it can be read back, and the fallback says who it is with.
          guard let id = sent.chatID, let chat = try? await target.chat(id) else {
            return start.chatName(content)
          }
          return chat.name
        })
    }
  }

  /// A tool's own refusal of its content, recorded as `content_refused`.
  private static func reading<Content>(
    _ content: () async throws -> Content
  ) async throws -> Content {
    do {
      return try await content()
    } catch let failure as MCPToolFailure where failure.denial == nil {
      throw MCPToolFailure(failure.message, denial: .contentRefused)
    }
  }

  /// The repeat, then the content `admitting` reads, then the rate limit, then the send.
  private func once(
    _ tool: String, _ arguments: MCPArguments, caller: MCPCaller,
    admitting: () async throws -> Admitted
  ) async throws -> Outcome {
    let requestID = try arguments.string(
      "client_request_id", length: MCPSendTools.requestIdentifierLimit)
    if let requestID {
      let claim = await replays.claim(
        clientID: caller.clientID, requestID: requestID,
        content: arguments.fingerprint(of: tool, excluding: "client_request_id"))
      if claim != .fresh { return try Self.repeated(claim) }
    }
    func settle(_ answer: MCPSendReplays.Claim?) async {
      guard let requestID else { return }
      await replays.settle(clientID: caller.clientID, requestID: requestID, as: answer)
    }

    let admitted: Admitted
    do {
      admitted = try await admitting()
      if admitted.isMetered { try await reserve(for: caller) }
    } catch {
      await settle(nil)
      throw error
    }
    do {
      let outcome = try await send(admitted, caller: caller)
      await settle(.finished(outcome.message))
      return outcome
    } catch let error where InterfaceError.leavesOutcomeUnknown(error) {
      await settle(.unconfirmed)
      throw MCPToolFailure(
        "The server could not confirm that Messages did this, and it may have. Look in the chat "
          + "before trying again, so that nothing reaches anybody twice.")
    } catch {
      await settle(nil)
      throw error
    }
  }

  /// What a call is answered whose `client_request_id` is already claimed.
  private static func repeated(_ claim: MCPSendReplays.Claim) throws -> Outcome {
    switch claim {
    case .finished(let message):
      return Outcome(message: message, isRepeat: true)
    case .unconfirmed:
      throw MCPToolFailure(
        "The first call with this client_request_id was never confirmed, and what it sent may "
          + "have arrived. Nothing was sent again. Look in the chat: only if it is not there, "
          + "send it with a new client_request_id.")
    case .differentContent:
      throw MCPToolFailure(
        "This client_request_id was already used for a different send in the last ten "
          + "minutes. Use a new client_request_id for each new message.",
        denial: .contentRefused)
    case .inFlight, .fresh:
      throw MCPToolFailure(
        "A send with this client_request_id is still in progress. Nothing was sent again; "
          + "call once more in a few seconds for its result.")
    }
  }

  /// Rules 3 to 5: the chat `chatID` names, if this caller may send to it.
  private func admit(chatID: String, caller: MCPCaller) async throws -> MCPChatReference {
    let allowlist = await controls.allowlist(caller.clientID)
    try requireReach(caller, allowlist: allowlist)
    let chat = try await resolve(chatID)
    if case .chats(let entries) = allowlist {
      guard let chat, try await names(chat, anyOf: entries) else {
        throw MCPToolFailure(
          "This access token may not send to that chat. It can send only to the chats chosen "
            + "for it. The person who runs the server can change them with Edit, beside the "
            + "token on the Agent & MCP page in the server app.",
          denial: .chatNotAllowed)
      }
    }
    guard let chat else {
      throw MCPToolFailure(MCPDataError.unknownChat.body, denial: .unknownChat)
    }
    return chat
  }

  /// Rule 3.
  private func requireReach(_ caller: MCPCaller, allowlist: MCPChatAllowlist) throws {
    guard caller.isRemote, allowlist == .unrestricted else { return }
    throw MCPToolFailure(
      "This request reached the server from outside its local network, and this access "
        + "token has no list of chats it may send to, so it cannot send from here. The "
        + "person who runs the server can create a token with a list of allowed chats on "
        + "the Agent & MCP page in the server app.",
      denial: .allowlistRequired)
  }

  /// The chat an identifier names, or nil when it names none.
  private func resolve(_ chatID: String) async throws -> MCPChatReference? {
    do {
      return try await target.chat(chatID)
    } catch MCPDataError.unknownChat {
      return nil
    }
  }

  /// Whether any allowlist entry resolves to `chat`'s row. An entry that names no chat any
  /// longer admits nothing.
  private func names(_ chat: MCPChatReference, anyOf entries: [String]) async throws -> Bool {
    for entry in entries {
      if let allowed = try await resolve(entry), allowed.row == chat.row { return true }
    }
    return false
  }

  private func reserve(for caller: MCPCaller) async throws {
    let limit = await controls.sendsPerHour()
    switch await limiter.reserve(for: caller.clientID, limit: limit) {
    case .granted:
      return
    case .tooSoon(let retryAfter):
      throw MCPToolFailure(
        "This access token sent something a moment ago. Wait "
          + "\(Self.seconds(retryAfter)) before sending again; nothing was sent.",
        denial: .rateLimited)
    case .spent(let retryAfter):
      throw MCPToolFailure(
        "This access token has used its \(limit) sends for this hour, so nothing was sent. "
          + "It can send again in about \(Self.minutes(retryAfter)).",
        denial: .rateLimited)
    }
  }

  private func send(_ admitted: Admitted, caller: MCPCaller) async throws -> Outcome {
    let message =
      if let expected = admitted.expected {
        try await controls.sending(expected, admitted.send)
      } else {
        try await admitted.send()
      }
    if admitted.isAnnounced {
      await controls.sent(
        MCPSendNotice(
          tool: admitted.tool, clientID: caller.clientID,
          chatName: await admitted.chatName(message), scheduledFor: message.scheduledFor,
          scheduler: message.scheduler, repeats: message.repeats))
    }
    return Outcome(message: message, isRepeat: false)
  }

  private static func seconds(_ interval: TimeInterval) -> String {
    let count = max(1, Int(interval.rounded(.up)))
    return count == 1 ? "1 second" : "\(count) seconds"
  }

  private static func minutes(_ interval: TimeInterval) -> String {
    let count = max(1, Int((interval / 60).rounded(.up)))
    return count == 1 ? "1 minute" : "\(count) minutes"
  }
}
