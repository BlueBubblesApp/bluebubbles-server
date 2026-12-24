//  SendCache
//  One `tempGuid`, one send, and one answer however many times it is asked for.
//
//  A client picks a `tempGuid` for a send so it can recognize the message when it comes back.
//  Echoed on the response with no record kept, a client that retries a send it never got an
//  answer to sends the message a SECOND TIME, into a real conversation, with nothing to
//  notice.
//
//  **Hydration widens the window rather than narrowing it.** Every message-bearing route
//  holds its response until the row appears in `chat.db` — up to 60 seconds for a send, 30
//  for an edit (`SendHydrationPolicy`) — so a client, or a proxy in front of this server,
//  with a shorter timeout is MORE likely to retry than one answered immediately. The retry is
//  the client behaving correctly; sending twice is this server's part to fix.
//
//  So a `tempGuid` is held for the whole life of its send and remembered after it:
//
//  - **While the send is in flight**, the same request again WAITS for it and is given
//    whatever it ends in: its answer, or its error if it truly failed. Refusing it would show
//    the person a failed message for one that is sending, and their retry of that, under a
//    new id, would send it twice. A DIFFERENT request under a running id is refused with the
//    reference's own sentence ("Message is already queued to be sent (Temp GUID: …)!"):
//    it is not a retry, and it cannot be sent under an id another send holds.
//  - **Once the send has answered**, the same request again is given that answer, the
//    message it sent, without sending anything. A client whose connection dropped before the
//    response arrived gets what it missed.
//  - **A send that failed is forgotten.** A thrown send, including the 500 a text send gives
//    for a row Messages failed, is one the client SHOULD be able to retry, so it sends again.
//
//  The memory is keyed by the id AND the request. A retry is the same request, byte for byte
//  in its fields, to the same path; the same id with different fields or on another route is
//  a different send that happens to reuse an id, and it sends as it always did rather than
//  being answered with a message it did not ask for. That is the failure an idempotency key
//  has that an in-flight guard does not, and matching the request is what keeps it out.
//
//  WHAT THE REFERENCE DOES, AND WHY THIS IS NOT A TRANSCRIPTION
//  The reference keeps an `EventCache` of temp GUIDs, and its HTTP routes `add` before the
//  send and `remove` after — but they never `find`, so on the HTTP surface the cache changes
//  nothing. The only reader is its SOCKET send path, which refuses a duplicate with the
//  sentence above. This server has no inbound socket commands at all (`SocketServer`'s
//  header records that as a decision), so transcribing the cache literally would add a
//  structure nothing reads. The wire is unchanged: a remembered answer is the same 200 and
//  the same message the first request got.
//
//  A wait is bounded, and so is a claim. The router cuts every send route at its response
//  timeout (`RouteTable.defaultResponseTimeout`), and a cut send still releases its claim,
//  so no send can hold one longer than that. A claim older than it belongs to a send that is
//  not running (a release that never happened), and is treated as gone: a request waiting
//  on it is refused with the sentence above at that deadline, rather than left hanging, and
//  the next request under the id sends. The reference purges its cache every six hours,
//  which for a leaked id would be six hours of refusals. A remembered answer is kept only
//  while a retry of it is still coming.

import BBCore
import BBHTTPAPI
import BBInterfaces
import Foundation

/// The id a send is claimed under, and the request it arrived in.
package struct SendClaim: Sendable {

  /// What makes two requests the same send: the path, which names the route and any path
  /// parameter, and every field the request carried. A form's file is not a field; its name
  /// and the send's other fields are.
  struct Request: Hashable, Sendable {
    let path: String
    let fields: JSONValue
  }

  /// The client's `tempGuid`, or a chunked upload's transfer id. Nil or empty claims nothing.
  package let id: String?
  let request: Request

  package init(_ id: String?, path: String, fields: JSONValue) {
    self.id = id.flatMap { $0.isEmpty ? nil : $0 }
    request = Request(path: path, fields: fields)
  }

  /// The claim a route makes for its request, with the fields it read the request into.
  init(_ id: String?, for request: APIRequestContext, fields: RequestValues) {
    self.init(id, path: request.path, fields: fields.raw)
  }
}

/// Tracks which `tempGuid`s have a send in flight, and what each recent send answered.
package actor SendCache {

  /// What a request under a claim may do.
  package enum Admission<Answer: Sendable>: Sendable {
    /// Run the send, then `finish` or `abandon` it with this ticket.
    case send(SendTicket)
    /// The same request is already sending: wait for it with `join`, until `deadline`.
    case wait(SendTicket, deadline: Duration)
    /// A different send holds the id; refuse this one.
    case refuse
    /// This request already sent and was answered: answer it again, and send nothing.
    case answered(Answer)
  }

  /// The longest a send can hold its claim: the router cuts a send route at its response
  /// timeout, and the cut send releases. Past it a claim is one nothing will release.
  package static let defaultClaimLifetime = RouteTable.defaultResponseTimeout

  /// Bounded, because the key is client-supplied: a client looping on a fresh GUID must not
  /// be able to grow this without limit. At the cap a send goes ahead unclaimed, which at
  /// worst allows the duplicate this exists to prevent — the same outcome as not having the
  /// cache, and never a refusal of a legitimate send.
  package static let defaultCapacity = 4096

  /// Ten minutes: a retry follows the timeout that prompted it, and no client waits on a send
  /// for anywhere near that long. Past it the same request sends again.
  package static let defaultAnswerTTL: Duration = .seconds(600)

  /// Fewer than the claims, because each holds the serialized message it answered with. At
  /// the cap the oldest is forgotten, which at worst lets a late retry send again.
  package static let defaultAnswerCapacity = 512

  /// How long a settled send's outcome is kept for a waiter that registered late. A waiter
  /// registers on its own task (`awaitContinuation`), so the send it joined can settle
  /// first; this is how that waiter still gets the outcome, failure included.
  private static let settledTTL: Duration = .seconds(60)

  private struct InFlight {
    let token: UInt64
    let request: SendClaim.Request
    let startedAt: ContinuousClock.Instant
    var waiters: [OnceContinuation<any Sendable>]
  }

  private struct Answered: Sendable {
    let request: SendClaim.Request
    let answer: any Sendable
  }

  private struct Settled: Sendable {
    let outcome: Result<any Sendable, any Error>
  }

  private let capacity: Int
  private let claimLifetime: Duration
  private var inFlight: [String: InFlight] = [:]
  private var answers: BoundedCache<String, Answered>
  private var settled: BoundedCache<UInt64, Settled>
  private var nextToken: UInt64 = 0

  package init(
    capacity: Int = SendCache.defaultCapacity,
    claimLifetime: Duration = SendCache.defaultClaimLifetime,
    answerCapacity: Int = SendCache.defaultAnswerCapacity,
    answerTTL: Duration = SendCache.defaultAnswerTTL
  ) {
    self.capacity = max(1, capacity)
    self.claimLifetime = claimLifetime
    answers = BoundedCache(capacity: answerCapacity, ttl: answerTTL)
    settled = BoundedCache(capacity: answerCapacity, ttl: Self.settledTTL)
  }

  /// Decides what a request under `claim` does: send, wait for the send it repeats, be
  /// refused, or be answered from memory.
  ///
  /// An absent id always sends: a client that named nothing cannot be deduplicated, and
  /// refusing every anonymous send would break every client that does not send one. An
  /// answer remembered for a DIFFERENT request under the id is not this request's, so it
  /// sends.
  package func admit<Answer: Sendable>(
    _ claim: SendClaim, answering: Answer.Type
  ) -> Admission<Answer> {
    guard let id = claim.id else { return .send(SendTicket(id: nil, token: SendTicket.unclaimed)) }
    if let running = inFlight[id] {
      let age = ContinuousClock.now - running.startedAt
      if age >= claimLifetime {
        // Nothing will release it. Its waiters are refused, and this request takes the id.
        settle(id: id, token: running.token, .failure(WriteHandlers.alreadySending(id)))
      } else if running.request == claim.request {
        return .wait(SendTicket(id: id, token: running.token), deadline: claimLifetime - age)
      } else {
        return .refuse
      }
    }
    if let answered = answers[id], answered.request == claim.request,
      let answer = answered.answer as? Answer
    {
      return .answered(answer)
    }
    // At the cap the send goes ahead unclaimed, and its answer is still remembered.
    guard inFlight.count < capacity else {
      return .send(SendTicket(id: id, token: SendTicket.unclaimed))
    }
    nextToken += 1
    inFlight[id] = InFlight(
      token: nextToken, request: claim.request, startedAt: .now, waiters: [])
    return .send(SendTicket(id: id, token: nextToken))
  }

  /// Releases the claim of a send that answered, gives the answer to every request waiting
  /// on it, and remembers it for a retry.
  package func finish(_ ticket: SendTicket, of claim: SendClaim, answering answer: some Sendable) {
    guard let id = ticket.id else { return }
    answers.insert(Answered(request: claim.request, answer: answer), for: id)
    settle(id: id, token: ticket.token, .success(answer))
  }

  /// Releases the claim of a send that failed and hands its error to every request waiting
  /// on it. Nothing is remembered, so the next retry sends.
  package func abandon(_ ticket: SendTicket, failing error: any Error) {
    guard let id = ticket.id else { return }
    settle(id: id, token: ticket.token, .failure(error))
  }

  /// Adds a waiter to the send `ticket` names, or resolves it at once if that send has
  /// already settled.
  package func join(_ ticket: SendTicket, _ waiter: OnceContinuation<any Sendable>) {
    guard let id = ticket.id else { return }
    if var running = inFlight[id], running.token == ticket.token {
      guard !waiter.isResolved else { return }
      running.waiters.append(waiter)
      inFlight[id] = running
    } else if let outcome = settled[ticket.token]?.outcome {
      waiter.resume(with: outcome)
    } else {
      // Settled so long ago that the outcome is gone: nothing can be said about it.
      waiter.resume(throwing: WriteHandlers.alreadySending(id))
    }
  }

  /// Drops a waiter that stopped waiting (its deadline passed, or its request was canceled).
  package func leave(_ ticket: SendTicket, _ waiter: OnceContinuation<any Sendable>) {
    guard let id = ticket.id, var running = inFlight[id], running.token == ticket.token else {
      return
    }
    running.waiters.removeAll { $0 === waiter }
    inFlight[id] = running
  }

  private func settle(id: String, token: UInt64, _ outcome: Result<any Sendable, any Error>) {
    guard token != SendTicket.unclaimed else { return }
    settled.insert(Settled(outcome: outcome), for: token)
    // A claim already taken over belongs to a later send; this one only records its outcome.
    guard let running = inFlight[id], running.token == token else { return }
    inFlight[id] = nil
    for waiter in running.waiters { waiter.resume(with: outcome) }
  }

  /// How many claims are outstanding. For tests and diagnostics.
  package var count: Int { inFlight.count }

  /// How many requests are waiting on a send. For tests and diagnostics.
  package var waitingCount: Int { inFlight.values.reduce(0) { $0 + $1.waiters.count } }

  /// How many answers are remembered. For tests and diagnostics.
  package var answeredCount: Int { answers.count }
}

/// Which claim a send or a waiter holds. `id` is nil for a send under no id; `token` is
/// `unclaimed` for one that went ahead without a claim because the cache was full.
package struct SendTicket: Sendable {
  static let unclaimed: UInt64 = 0

  let id: String?
  let token: UInt64
}

/// Composed by the send handlers alone; see `HandlerCapabilities`.
package protocol SendDeduplicating: Sendable {
  var sendCache: SendCache { get }
}
