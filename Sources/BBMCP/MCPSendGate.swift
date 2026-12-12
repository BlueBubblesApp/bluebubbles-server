//  MCPSendGate
//  The rules a send must pass, in one place and in one order, and the send itself.
//
//  Sending is the one thing an assistant does that reaches other people and cannot be taken
//  back, and what it sends can be steered by a message it read. So no tool sends on its own:
//  each hands the gate a chat and its content, and the gate decides. The order is fixed,
//  because the first rule that refuses is the one the caller is told and the one recorded:
//
//  1. **The Allow Sending switch.** Off, no token sends, whatever it was granted. Asked on
//     every call (the tool's `admission`), ahead of the grant.
//  2. **The token's send grant**, which the endpoint checks for every tool.
//  3. **Where the request came from.** A caller from beyond the local network may send only
//     to chats on its token's allowlist, and with no allowlist may not send at all: a token
//     that leaked can then reach only the conversations its owner chose.
//  4. **The allowlist**, whenever the token has one, wherever the caller is.
//  5. **The chat exists.** A send names a chat a read returned; nothing here creates one.
//  6. **The content**: what the tool itself bounds (length, a known reaction, a message that
//     is in that chat).
//  7. **The rate limit** (`MCPSendLimiter`).
//
//  A token with an allowlist that names a chat it may not send to is told only that: the
//  allowlist is judged before existence, so such a token cannot learn which chats exist.
//
//  **A repeat is answered before the rate limit, and is not a send.** A client that timed
//  out waiting retries the same call, and the visible failure is the message arriving twice.
//  A call that carries a `client_request_id` this token used in the last ten minutes gets
//  the first call's result back and nothing is sent, so it draws on no budget and is not
//  held to the gap. Judged after it would refuse the retry as too soon, which a client reads
//  as a failed send and tries again later, when the suppression has lapsed.
//
//  Two chat identifiers name one chat when they resolve to one row (`MCPChatReference`).
//  Resolution is the interfaces', by the chat match plan, so an allowlist entry that names a
//  service admits only that service's conversation, and no identifier is compared here.
//
//  The gate reads no setting and no token row. What the operator chose reaches it through
//  `MCPSendControls`, closures the service fills from its own scope.

import BBCore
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

/// A send that went out, for the notification on the Mac.
package struct MCPSendNotice: Sendable, Equatable {
  package let tool: String
  package let clientID: String
  /// What a person would call the chat. For the screen only; see `MCPChatReference.name`.
  package let chatName: String

  package init(tool: String, clientID: String, chatName: String) {
    self.tool = tool
    self.clientID = clientID
    self.chatName = chatName
  }
}

/// What the operator chose, asked when a send needs it so a change is in force on the next
/// call.
package struct MCPSendControls: Sendable {
  package var isSendingAllowed: @Sendable () async -> Bool
  /// The most sends one token may make in an hour.
  package var sendsPerHour: @Sendable () async -> Int
  /// The allowlist of the token with this row id. A token that cannot be read answers an
  /// empty list, never `unrestricted`: the unreadable case must not be the wider one.
  package var allowlist: @Sendable (_ clientID: String) async -> MCPChatAllowlist
  /// Told of every refusal, inside the caller's `AuditContext`.
  package var refused: @Sendable (MCPSendRefusal) async -> Void
  /// Told of every send that went out.
  package var sent: @Sendable (MCPSendNotice) async -> Void

  package init(
    isSendingAllowed: @escaping @Sendable () async -> Bool,
    sendsPerHour: @escaping @Sendable () async -> Int = { MCPSendLimiter.standardLimit },
    allowlist: @escaping @Sendable (_ clientID: String) async -> MCPChatAllowlist,
    refused: @escaping @Sendable (MCPSendRefusal) async -> Void = { _ in },
    sent: @escaping @Sendable (MCPSendNotice) async -> Void = { _ in }
  ) {
    self.isSendingAllowed = isSendingAllowed
    self.sendsPerHour = sendsPerHour
    self.allowlist = allowlist
    self.refused = refused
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
/// sent is kept only as a hash, to tell a retry from an identifier reused for something else.
actor MCPSendReplays {

  static let window: TimeInterval = 600

  enum Claim: Equatable {
    /// Nothing is held for this identifier; it is now claimed for the caller.
    case fresh
    /// The first call has not finished.
    case inFlight
    case finished(MCPSentMessage)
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
    var result: MCPSentMessage?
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
      entries[key] = Entry(at: now, content: content, result: nil)
      return .fresh
    }
    guard entry.content == content else { return .differentContent }
    return entry.result.map(Claim.finished) ?? .inFlight
  }

  func finish(clientID: String, requestID: String, result: MCPSentMessage) {
    entries[Key(clientID: clientID, requestID: requestID)]?.result = result
  }

  /// Gives a claim up, for a send that was refused or failed, so the caller may try again.
  func abandon(clientID: String, requestID: String) {
    entries[Key(clientID: clientID, requestID: requestID)] = nil
  }
}

// MARK: - The gate

package struct MCPSendGate: Sendable {

  /// What a tool hands the gate once it has read its arguments.
  package struct Request<Content: Sendable>: Sendable {
    package let tool: String
    package let chatID: String
    /// The caller's own identifier for this send, when it gave one.
    package let requestID: String?
    /// Checks and returns what is to be sent, once the chat is known. A refusal it throws
    /// is recorded as the content being refused.
    package let content: @Sendable (MCPChatReference) async throws -> Content
    /// A value that differs when the content does, to tell a retry from a reused identifier.
    package let fingerprint: @Sendable (Content) -> Int
    package let send: @Sendable (Content, any MCPSendTarget) async throws -> MCPSentMessage
  }

  package struct Outcome: Sendable, Equatable {
    package let message: MCPSentMessage
    /// True when this call sent nothing and is the result of an earlier one.
    package let isRepeat: Bool
  }

  let target: any MCPSendTarget
  private let controls: MCPSendControls
  private let limiter: MCPSendLimiter
  private let replays: MCPSendReplays

  /// - Parameter clock: what the limit and the repeat window are measured on. The gate keeps
  ///   both for as long as it lives, so build one per endpoint.
  package init(
    target: any MCPSendTarget, controls: MCPSendControls, clock: any BBClock = SystemClock()
  ) {
    self.target = target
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
        "Sending is switched off on this server, so no access token can send a message or a "
          + "reaction. The person who runs the server can turn on Allow Sending under "
          + "Integrations, MCP Server, in the server app.",
        denial: .sendingDisabled)
    }
    return nil
  }

  /// What `caller` may still send this hour: nothing while sending is off or the token
  /// lacks the grant.
  package func budget(for caller: MCPCaller) async -> (perHour: Int, remaining: Int) {
    let limit = await controls.sendsPerHour()
    guard caller.grants.contains(.send), await controls.isSendingAllowed() else {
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

    let content: Content
    do {
      content = try await request.content(chat)
    } catch let failure as MCPToolFailure where failure.denial == nil {
      throw MCPToolFailure(failure.message, denial: .contentRefused)
    }

    guard let requestID = request.requestID else {
      try await reserve(for: caller)
      return try await send(request, content: content, chat: chat, caller: caller)
    }
    switch await replays.claim(
      clientID: caller.clientID, requestID: requestID, content: request.fingerprint(content))
    {
    case .finished(let message):
      return Outcome(message: message, isRepeat: true)
    case .inFlight:
      throw MCPToolFailure(
        "A send with this client_request_id is still in progress. Nothing was sent again; "
          + "call once more in a few seconds for its result.")
    case .differentContent:
      throw MCPToolFailure(
        "This client_request_id was already used for a different send in the last ten "
          + "minutes. Use a new client_request_id for each new message.",
        denial: .contentRefused)
    case .fresh:
      do {
        try await reserve(for: caller)
        let outcome = try await send(request, content: content, chat: chat, caller: caller)
        await replays.finish(
          clientID: caller.clientID, requestID: requestID, result: outcome.message)
        return outcome
      } catch {
        await replays.abandon(clientID: caller.clientID, requestID: requestID)
        throw error
      }
    }
  }

  /// Rules 3 to 5: the chat `chatID` names, if this caller may send to it.
  private func admit(chatID: String, caller: MCPCaller) async throws -> MCPChatReference {
    let allowlist = await controls.allowlist(caller.clientID)
    if caller.isRemote, allowlist == .unrestricted {
      throw MCPToolFailure(
        "This request reached the server from outside its local network, and this access "
          + "token has no list of chats it may send to, so it cannot send from here. The "
          + "person who runs the server can create a token with a list of allowed chats under "
          + "Integrations, MCP Server, in the server app.",
        denial: .allowlistRequired)
    }
    let chat = try await resolve(chatID)
    if case .chats(let entries) = allowlist {
      guard let chat, try await names(chat, anyOf: entries) else {
        throw MCPToolFailure(
          "This access token may not send to that chat. It can send only to the chats that "
            + "were chosen when the token was created.",
          denial: .chatNotAllowed)
      }
    }
    guard let chat else {
      throw MCPToolFailure(MCPDataError.unknownChat.body, denial: .unknownChat)
    }
    return chat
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

  private func send<Content: Sendable>(
    _ request: Request<Content>, content: Content, chat: MCPChatReference, caller: MCPCaller
  ) async throws -> Outcome {
    let message = try await request.send(content, target)
    await controls.sent(
      MCPSendNotice(tool: request.tool, clientID: caller.clientID, chatName: chat.name))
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
