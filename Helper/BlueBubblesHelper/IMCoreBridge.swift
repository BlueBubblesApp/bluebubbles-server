//  IMCoreBridge
//  The Messages helper's half of the contract, against IMCore, from inside Messages.app.
//
//  It conforms to `MessagesHelperSurface`: every role but FaceTime's, which runs in a
//  different helper in a different app, and without connection state, which is the server's
//  to know. One file per role (`IMCoreBridge+Sending`, `+Chats`, …); this one holds the class
//  and the plumbing every role shares. How inbound events are observed is
//  `EventObservation`, and the rung each one reached is `docs/OBSERVATION_LADDER.md`.
//
//  This target depends on the contract and the helper's shared code, never on the server:
//  it must not pull server code into another process's address space.
//
//  See `.claude/docs/private-api.md`.

import AppKit
import BBPrivateAPIContract
import Foundation
import HelperShared

/// Implements the Private API surface against IMCore, from inside Messages.app.
/// `@MainActor`, and that is the load-bearing part.
///
/// IMCore requires the main thread and enforces it with `dispatch_assert_queue()`, which
/// raises `EXC_BREAKPOINT`: `__builtin_trap`, not an `NSException`. No `@try/@catch` can
/// catch it; the process dies. Measured: a send from a cooperative-pool thread delivered the
/// message and then took Messages down, with `_dispatch_assert_queue_fail` at the top of the
/// crash report.
///
/// The shipping Objective-C helper never hit this, and not because it handled threading
/// carefully: its socket library was constructed with
/// `delegateQueue:dispatch_get_main_queue()`, so every callback and therefore every IMCore
/// call beneath it was already on the main thread. It got the property for free and never
/// had to name it.
///
/// This helper reads on its own `Thread` and dispatches into Swift `Task`s, which run on the
/// cooperative pool: never main. So the guarantee has to be stated, and `@MainActor` is how
/// Swift states it: the isolation is checked at compile time, and `await` **suspends** rather
/// than blocking. Forcing the hop with `DispatchQueue.main.sync` inside `IMCoreRuntime`
/// also works, but blocks a helper thread on every call and cannot run under `swift test` at
/// all, because a test host does not drain the main queue.
@MainActor
package final class IMCoreBridge: MessagesHelperSurface {

  package init() {}

  /// The one bridge, reached from the dispatch point.
  ///
  /// A singleton because it is stateless and because constructing it requires the main
  /// actor: a socket client running on its own thread has nowhere to build one. Reaching
  /// it here is what lets the isolation flow from the request handler rather than from the
  /// object graph.
  package static let shared = IMCoreBridge()

  /// Runs an IMCore call and translates a lookup failure into the contract's vocabulary.
  ///
  /// The distinction preserved here is the one that matters to a user: a selector that
  /// moved in a macOS release is `unavailableOnThisOS` and will never work here, while a
  /// rejection from Messages is `rejectedByMessages` and might work next time. Collapsing
  /// them into one error would make an OS upgrade look like a transient failure. An
  /// exhausted version ladder is the first kind, which is why the ladders throw
  /// `IMCoreLookupError` (`IMCoreRuntime.requireResponding`), translated here.
  ///
  /// Everything else the body throws is already a `PrivateAPIError`, thrown at the site that
  /// knows which it is: `notFound` for a chat, message, transfer or file that does not exist,
  /// `invalidRequest` for a request no Messages could carry out, `rejectedByMessages` for a
  /// refusal. The first two are the caller's and never retried; one error type for all three
  /// made "no such chat" read as "Messages said no, try again".
  ///
  /// `method` defaults to `#function`, which is evaluated AT THE CALL SITE, so the error
  /// names `sendMessage(_:)` rather than `translating(_:)`. Evaluated inside the body it
  /// would name the wrapper every time, making every "unavailable on this macOS" report
  /// identical.
  func translating<T>(
    _ method: String = #function,
    _ body: () throws -> T
  ) throws -> T {
    do {
      return try body()
    } catch let lookup as IMCoreLookupError {
      throw lookup.privateAPIError(method: method)
    }
  }

  /// The chat a loaded message item belongs to.
  ///
  /// Edits and retractions are sent BY the chat, but a client addresses them by message
  /// GUID alone, so the chat has to be recovered from the item. IMCore exposes it through
  /// the item's own chat identifier, and a message that names a chat IMCore has forgotten
  /// is a real state (a deleted conversation), so it is reported rather than crashed on.
  static func chat(owning item: AnyObject, fallbackGUID: String?) throws -> IMChat {
    // `chatGUID` is the second rung, read only where the first answered nothing.
    let identifier =
      IMCoreRuntime.readString(item, "chatIdentifier")
      ?? IMCoreRuntime.readString(item, "chatGUID", absence: .expected)

    for candidate in [identifier, fallbackGUID].compactMap({ $0 }) {
      if let chat = ((try? IMChatRegistry.chat(guid: candidate)) ?? nil) {
        return chat
      }
    }
    throw PrivateAPIError.notFound(
      "could not find the conversation this message belongs to"
    )
  }

  /// The ChatKit conversation for a chat GUID.
  ///
  /// Every write goes through one of these. Recovering the conversation from the message
  /// instead cannot work: an `IMMessageItem` fetched by GUID reports `chatIdentifier = nil`.
  /// The chat GUID travels with the request, resolved by the server from chat.db.
  ///
  /// **The failure names IMCore, not ChatKit, and that is measured rather than assumed.**
  /// A message blaming ChatKit ("ChatKit does not know a conversation with GUID …") sends
  /// the investigation into ChatKit's conversation tracking, which is not where the miss
  /// is. Disassembled on 26.5.2:
  ///
  ///     -[CKConversationList conversationForExistingChatWithGUID:]
  ///       nil if the GUID is nil or empty
  ///       else [[IMChatRegistry sharedRegistry] existingChatWithGUID:] -> _conversationForChat:
  ///     -[CKConversationList _conversationForChat:]
  ///       nil ONLY when the chat argument is nil (cbz x19); otherwise it returns the
  ///       tracked conversation or begins tracking one
  ///
  /// So a nil here means IMCore found no chat, exactly as `IMChatRegistry.requireChat`
  /// would report on the text path. ChatKit is never the thing that is missing, and saying
  /// it is points the reader at the wrong framework.
  func requireConversation(_ chat: ChatIdentifier) throws -> CKConversation {
    guard let conversation = try CKConversationList.conversation(guid: chat.rawValue) else {
      // The same error the text path raises, from the same helper, because it is the same
      // miss: a mangled GUID explains itself there too.
      throw PrivateAPIErrorBridge.noSuchChat(chat.rawValue)
    }
    return conversation
  }

  /// The conversation a SEND goes through, refused when the GUID named a service its chat is
  /// not on. The conversation wraps the very chat `existingChatWithGUID:` answers (above), so
  /// checking that chat's account checks this conversation's; see
  /// `IMChatRegistry.requireChat(forSending:)`.
  func requireConversation(forSending chat: ChatIdentifier) throws -> CKConversation {
    try IMChatRegistry.requireService(for: chat)
    return try requireConversation(chat)
  }
}
