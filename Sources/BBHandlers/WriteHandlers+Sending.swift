//  WriteHandlers+Sending
//  Sending: text, an attachment, or several parts in order.
//
//  One slice of `WriteHandlers`; the entry point that registers every slice is in
//  `WriteHandlers.swift`.

import BBCore
import BBDiagnostics
import BBHTTPAPI
import BBInterfaces
import BBPrivateAPIContract
import BBRouteContract
import BBSerialization
import Foundation

extension WriteHandlers {
  static func registerSending(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding & UploadStoring & SendDeduplicating
  ) {
    registry.register(.messageSendText, reading: context) { request, interfaces in
      let values = try request.values()

      let tempGUID = try values.read(MessageSendTextInput.tempGuid)
      return try await Self.send(
        claiming: SendClaim(tempGUID, for: request, fields: values), on: context,
        interfaces: interfaces,
        reply: .echoingTempGUIDFailingOnError
      ) {
        try await interfaces.sender.sendText(try MessageSender.SendTextRequest(v1: values))
      }
    }

    registry.register(.messageSendAttachment, reading: context) { request, interfaces in
      // The client's form (an `attachment` part and string fields) or a JSON `filePath`
      // for a file `attachment/upload` already staged. See `UploadedFileBody`.
      // `name` is what the staged file is presented as, outranking the part's filename.
      let body = try UploadedFileBody.parse(
        request, filePart: "attachment", uploads: context.uploads,
        nameField: MessageSendAttachmentInput.name.name
      )
      let values = body.values
      // A file that came in this form is deleted once the send ends; Messages has its own.
      return try await body.sending(from: context.uploads) {
        let tempGUID = try values.read(MessageSendAttachmentInput.tempGuid)
        // No `tempGuid` in the reply, and no error check. The reference echoes the temp GUID
        // only on text and multipart replies, and the attachment route answers 200 even for
        // a row whose `error` is set.
        return try await Self.send(
          claiming: SendClaim(tempGUID, for: request, fields: values), on: context,
          interfaces: interfaces, reply: .message
        ) {
          try await interfaces.sender.sendAttachment(
            MessageSender.SendAttachmentRequest(v1: values, filePath: body.path))
        }
      }
    }
  }

  static func registerMultipart(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding & SendDeduplicating & UploadStoring
  ) {
    registry.register(.messageSendMultipart, reading: context) { request, interfaces in
      let values = try request.values()

      let tempGUID = try values.read(MessageSendMultipartInput.tempGuid)
      return try await Self.send(
        claiming: SendClaim(tempGUID, for: request, fields: values), on: context,
        interfaces: interfaces,
        reply: .echoingTempGUIDFailingOnError
      ) {
        try await interfaces.sender.sendMultipart(
          MessageSender.SendMultipartRequest(v1: values, uploads: context.uploads))
      }
    }
  }

  /// What a send route answers with, around the message its send wrote.
  ///
  /// **A send answers with the MESSAGE**: the serialized row, as the reference does, so a
  /// client can read back the text, date, handle and chats of what it just sent. The cases
  /// differ in two things a client branches on, and each route names one rather than
  /// remembering a flag:
  ///
  /// - whether the client's `tempGuid` is echoed on the row, which is how it matches the
  ///   reply to the placeholder it drew;
  /// - whether a row Messages failed (a non-zero `error`) becomes a 500 carrying it.
  ///   **Only `text` and `multipart` do this.** It reads like something that should be
  ///   uniform and is not: `attachment` and `attachment/chunk` answer 200 with the failed
  ///   message in `data` and let the client read `error` itself, and a client that has been
  ///   shown a 200 for a failed attachment would start seeing 500s.
  enum SendReply {
    /// The row, 200 whatever its `error` says, with no `tempGuid`.
    case message
    /// The row with the client's `tempGuid` on it, 200 whatever its `error` says.
    case echoingTempGUID
    /// The row with the client's `tempGuid` on it, and a 500 carrying it when Messages
    /// failed the send.
    case echoingTempGUIDFailingOnError
  }

  /// Every send route's shape: claim the client's id, run the send, answer with the row.
  ///
  /// The claim is what makes one `tempGuid` one send. The hydration wait holds the response
  /// for up to a minute, long enough that a client times out and retries, and without the
  /// claim the retry puts a second message in somebody's conversation; see `SendCache`. A
  /// retry while the send runs waits for it, and one after it answered is given that answer
  /// again. A route that
  /// takes a `tempGuid` and sends through anything else can send twice, which is why the
  /// claim, the release and the reply are one call, and why `HandlerBoundaryPolicyTests`
  /// refuses a handler reaching `sendCache` outside this file.
  ///
  /// - Parameters:
  ///   - claim: the id the client resends under (`tempGuid`, or a chunked upload's transfer
  ///     id) and the request it came in. A nil id claims nothing and is never refused.
  ///   - reply: what the answer carries; see `SendReply`. Echoes the claim's id.
  static func send(
    claiming claim: SendClaim,
    on context: some SendDeduplicating,
    interfaces: ServerInterfaces,
    reply: SendReply,
    _ send: () async throws -> MessageSender.SendOutcome
  ) async throws -> RouteResult {
    try await claiming(claim, on: context) {
      try sendResult(try await send(), interfaces: interfaces, reply: reply, tempGUID: claim.id)
    }
  }

  /// Runs `work` under the client's claim, for a route whose answer is not a sent message:
  /// `chat/new`, which sends its first message as a side effect of creating the chat and
  /// answers with the chat. The same claim, release, wait and remembered answer as
  /// `send(claiming:on:interfaces:reply:_:)`, so a retried create cannot send twice.
  ///
  /// - Parameter claim: the client's `tempGuid` when the request sends something; a nil id
  ///   claims nothing and is never refused.
  static func claiming<Result: Sendable>(
    _ claim: SendClaim,
    on context: some SendDeduplicating,
    _ work: () async throws -> Result
  ) async throws -> Result {
    try await deduplicating(claim, on: context.sendCache, work)
  }

  /// Runs `send` under a claim, releasing it however the send ends.
  ///
  /// A wrapper rather than `defer { Task { await release() } }`: that releases AFTER the
  /// handler has returned, on a task nobody waits for, so there is a window where the client
  /// has its answer and the claim is still held. An `async` release the caller awaits on both
  /// paths has no window at all.
  ///
  /// A request that repeats a send still running waits for it and ends as it ends, so the
  /// client sees an error only when the send truly failed. Only an answer is remembered
  /// past that: a send that threw is one the client SHOULD retry, and remembering the
  /// failure would answer the next retry with it.
  private static func deduplicating<Result: Sendable>(
    _ claim: SendClaim,
    on cache: SendCache,
    _ send: () async throws -> Result
  ) async throws -> Result {
    switch await cache.admit(claim, answering: Result.self) {
    case .answered(let answer):
      return answer
    case .refuse:
      throw alreadySending(claim.id)
    case .wait(let ticket, let deadline):
      let id = claim.id
      let outcome: any Sendable = try await awaitContinuation(
        timeout: deadline,
        timeoutError: { alreadySending(id) },
        register: { await cache.join(ticket, $0) },
        abandon: { await cache.leave(ticket, $0) })
      guard let answer = outcome as? Result else { throw alreadySending(id) }
      return answer
    case .send(let ticket):
      do {
        let result = try await send()
        await cache.finish(ticket, of: claim, answering: result)
        return result
      } catch {
        await cache.abandon(ticket, failing: error)
        throw error
      }
    }
  }

  /// The refusal a duplicate gets.
  ///
  /// The reference refuses a duplicate `tempGuid` too, on HTTP and on its socket, with a 400.
  /// This is the socket's sentence, which names the id on every route; the status and the
  /// `error.type` are what a client branches on.
  static func alreadySending(_ tempGUID: String?) -> BadRequest {
    BadRequest("Message is already queued to be sent (Temp GUID: \(tempGUID ?? ""))!")
  }

  /// The answer for a send's outcome, shaped by `reply`.
  ///
  /// Called directly only by a route the client gives no id to resend under (a reaction,
  /// an edit, an unsend); every route that takes one goes through
  /// `send(claiming:on:interfaces:reply:_:)`.
  static func sendResult(
    _ outcome: MessageSender.SendOutcome,
    interfaces: ServerInterfaces,
    reply: SendReply,
    tempGUID: String? = nil
  ) throws -> RouteResult {
    let echoed: String? =
      switch reply {
      case .message: nil
      case .echoingTempGUID, .echoingTempGUIDFailingOnError: tempGUID
      }
    let data = interfaces.message.serialize(outcome, tempGUID: echoed)

    // The shape clients depend on most: Messages can accept a send and then fail it, the
    // row records that in `error`, and the reference reports it as a 500 carrying the same
    // message. That is how a client shows a red mark against what it just sent; a 200 would
    // tell it the send worked.
    if case .echoingTempGUIDFailingOnError = reply, MessageReader.sendFailed(outcome) {
      throw IMessageError(
        "Message failed to send!",
        message: "Message sent with an error. See attached message",
        data: data
      )
    }
    return .data(data)
  }
}
