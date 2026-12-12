//  SocketTransport+Sending
//  Requests out: correlating each with its reply through `TransactionStore`, choosing the
//  ONE helper an action goes to, and writing the length-prefixed frame. Never a broadcast;
//  see `write`.
//
//  One slice of `SocketTransport`; the type, its stored state and the subscriber streams are
//  in `SocketTransport.swift`.

import BBCore
import BBPrivateAPIContract
import Foundation
import Logging
import NIOCore

extension SocketTransport {

  @discardableResult
  package func request(
    action: String,
    data: WireJSON,
    timeout: Duration,
    to host: HelperHost
  ) async throws -> WireJSON? {
    let transactionId = UUID().uuidString
    // The first eight characters identify the attempt in a log without the whole UUID;
    // `data` is the payload and never appears: it carries the chat, the text, the paths.
    let tx = Logger.MetadataValue.string(String(transactionId.prefix(8)))
    logger.debug(
      "Private API request",
      metadata: [
        "action": .string(action),
        "tx": tx,
        "process": .string(host.bundleIdentifier),
      ])
    let started = ContinuousClock.now
    defer { connections.finished(transactionId) }
    do {
      // The write is handed to the store so it happens AFTER the continuation is
      // registered. Sending first is a race the helper wins on any reply it can produce
      // immediately.
      let reply = try await transactions.await(
        id: transactionId, action: action, timeout: timeout
      ) { [weak self] in
        guard let self else { return }
        try await self.write(
          action: action, data: data, transactionId: transactionId, host: host
        )
      }
      logger.debug(
        "Private API reply",
        metadata: [
          "action": .string(action),
          "tx": tx,
          "ms": .stringConvertible((ContinuousClock.now - started).milliseconds),
        ])
      return reply
    } catch let error as PrivateAPIError {
      if case .timedOut = error {
        // Warning, because a caller sat through the action's whole budget, which for a
        // change is two minutes.
        logger.warning(
          "Private API request timed out",
          metadata: [
            "action": .string(action),
            "tx": tx,
            "timeoutS": .stringConvertible(Int(timeout.seconds)),
          ])
      } else {
        logger.debug(
          "Private API request failed",
          metadata: [
            "action": .string(action),
            "tx": tx,
            "ms": .stringConvertible((ContinuousClock.now - started).milliseconds),
            "error": .string(Redaction.identifiers(in: String(describing: error))),
          ])
      }
      throw error
    } catch {
      logger.debug(
        "Private API request failed",
        metadata: [
          "action": .string(action),
          "tx": tx,
          "ms": .stringConvertible((ContinuousClock.now - started).milliseconds),
          "error": .string(Redaction.identifiers(in: String(describing: error))),
        ])
      throw error
    }
  }

  /// Sends an action to exactly ONE helper: the one registered as `host`.
  ///
  /// NEVER a broadcast to every connected client. The helper reconnects whenever the server
  /// restarts while Messages keeps running, so a second live connection from the SAME
  /// Messages process is the ordinary state: writing to all of them executes every action
  /// twice. Measured: three API calls produced six messages in chat.db, which means a real
  /// person received everything twice. A reconnect re-registers, and the registration names
  /// the newest connection, so that is where the action goes.
  ///
  /// A host that is not registered fails rather than falling through to another connection:
  /// a FaceTime action sent to Messages produces a confusing "unknown action" rather than an
  /// honest "the FaceTime helper is not connected", and a helper that has connected and not
  /// yet registered may be one the transport is about to refuse.
  ///
  /// Every failure here is one Messages never saw, so none of them is `rejectedByMessages`:
  /// that case reads as "Messages refused, try again", and a retry of a send that may already
  /// have gone out is a duplicate. A helper that is absent or gone is `notConnected`; a
  /// request the protocol cannot carry is `protocolMismatch`, which is never retried.
  private func write(
    action: String, data: WireJSON, transactionId: String?, host: HelperHost
  ) async throws {
    let payload = try Self.requestFrame(action: action, data: data, transactionId: transactionId)
    // The host is in the log line `request` writes; the case says what a caller can act on.
    guard let target = connections.connection(registeredAs: host) else {
      throw PrivateAPIError.notConnected
    }
    guard await deliver(payload, to: target, transactionId: transactionId) else {
      throw PrivateAPIError.notConnected
    }
  }

  /// The request envelope, framed, refused when the protocol cannot carry it.
  static func requestFrame(action: String, data: WireJSON, transactionId: String?) throws -> Data {
    let fields: [String: WireJSON]?
    switch data {
    case .object(let object): fields = object
    case .null: fields = nil
    default:
      throw PrivateAPIError.protocolMismatch("the data of a \(action) request is not an object")
    }
    let body = try JSONEncoder().encode(
      HelperProtocol.Request(action: action, transactionId: transactionId, data: fields)
    )
    do {
      return try HelperFraming.frame(body)
    } catch {
      throw PrivateAPIError.protocolMismatch(
        "a \(action) request of \(body.count) bytes exceeds the frame limit of "
          + "\(HelperProtocol.maximumFrameBytes)")
    }
  }

  /// Writes one frame, already length-prefixed (`requestFrame`), to one connection, and
  /// answers whether it left.
  ///
  /// A write that fails means the connection is gone, so it is dropped here, through `drop`,
  /// and the caller decides only what to try next. The transaction is recorded against the
  /// connection BEFORE the bytes leave, so a reply fast enough to finish the request first
  /// cannot leave a stale id behind, and is taken back off if the write fails: the caller
  /// tries another connection or fails the transaction itself, and this one never carried
  /// it.
  func deliver(
    _ payload: Data, to target: HelperConnections<any Channel>.Entry, transactionId: String?
  ) async -> Bool {
    let (key, channel) = (target.key, target.connection)
    var buffer = channel.allocator.buffer(capacity: payload.count)
    buffer.writeBytes(payload)
    if let transactionId { connections.carrying(transactionId, on: key) }
    do {
      try await channel.writeAndFlush(buffer).get()
      return true
    } catch {
      if let transactionId { connections.finished(transactionId) }
      logger.debug(
        "Dropping a dead helper connection",
        metadata: ["error": .string(Redaction.identifiers(in: String(describing: error)))])
      // Dropped now, so routing stops choosing it; its stranded transactions are failed in
      // the frame lane, behind any reply already read from it. No lane means the transport
      // is stopping, and `stop` fails everything outstanding.
      let stranded = drop(key)
      if !stranded.isEmpty { frames?.yield(.unanswerable(stranded)) }
      return false
    }
  }
}
