//  SocketTransport+Receiving
//  Frames in: the length-prefixed framing on the event loop, the one lane that drains
//  frames and closes in arrival order, and the decoding that resolves a reply or announces
//  an event.
//
//  One slice of `SocketTransport`; the type, its stored state and the subscriber streams are
//  in `SocketTransport.swift`.

import BBCore
import BBPrivateAPIContract
import Foundation
import Logging
import NIOCore

extension SocketTransport {

  /// The frame lane, opened on first use. Idempotent: every connection shares one.
  ///
  /// Each item is finished before the next is taken, a reply's resolution included, so a
  /// close is handled only after every frame its connection delivered before it.
  func openFrameLane() -> AsyncStream<Inbound>.Continuation {
    if let frames { return frames }
    let (stream, continuation) = AsyncStream<Inbound>.makeStream(
      bufferingPolicy: .unbounded)
    frames = continuation
    frameDrain.run { [weak self] in
      for await item in stream {
        guard let self else { return }
        switch item {
        case .frame(let payload, let channel):
          await self.handle(frame: payload, from: channel)
        case .closed(let channel):
          await self.remove(client: channel)
        case .unanswerable(let ids):
          await self.fail(ids, with: PrivateAPIError.notConnected)
        }
      }
    }
    return continuation
  }

  /// Fails each transaction in `ids`, awaited, so the lane moves on only once they are told.
  func fail(_ ids: Set<String>, with error: any Error) async {
    for id in ids { await transactions.fail(id: id, with: error) }
  }

  private func handle(frame: Data, from channel: any Channel) async {
    let message: HelperProtocol.Frame
    do {
      message = try HelperProtocol.Frame(frame: frame)
    } catch {
      await undecodable(frame)
      return
    }

    switch message {
    case .reply(let reply):
      // Awaited rather than spawned: the close that may follow this frame in the lane must
      // find the transaction already answered. Any reply is written from the helper's main
      // actor, so it is as good an answer to the liveness probe as the probe's own.
      answering(true, on: ObjectIdentifier(channel))
      if let failure = reply.failure {
        await transactions.fail(id: reply.transactionId, with: failure.error)
      } else {
        await transactions.resolve(id: reply.transactionId, with: reply.data)
      }
    case .event(let name, let fields):
      if name == HelperEventName.ping.rawValue {
        register(fields, from: channel)
      } else {
        announce(name: name, fields: fields)
      }
    }
  }

  /// Registers the helper whose `ping` this is, or refuses it.
  ///
  /// The version first, read on its own before anything else is decoded: a helper from
  /// another build is refused whatever it names, naming its version, and before it is
  /// registered, so no route, gate or send-backend choice ever counts it.
  private func register(_ fields: [String: WireJSON], from channel: any Channel) {
    let reported = fields[.protocolVersion]?.intValue
    let named = fields[.process]?.stringValue ?? "unknown"
    if let refusal = HelperProtocol.refusal(ofReportedVersion: reported) {
      logger.error(
        "Helper speaks a different protocol from this server; closing it",
        metadata: [
          "process": .string(named),
          "reported": .string(reported.map(String.init) ?? "none"),
          "expected": .stringConvertible(HelperProtocol.version),
        ])
      refuse(channel, host: HelperHost(rawValue: named), reason: refusal)
      return
    }
    let registration: HelperRegistration
    do {
      registration = try HelperRegistration(wire: WireReader(event: .ping, fields: fields))
    } catch {
      // The same version and a registration that does not decode: nothing this server can
      // serve, and nothing to announce but the refusal.
      logger.error(
        "Helper registration could not be read; closing it",
        metadata: ["process": .string(named), "error": .string(Redaction.error(error))])
      refuse(
        channel, host: HelperHost(rawValue: named), reason: "its registration could not be read")
      return
    }
    let process = registration.host
    let key = ObjectIdentifier(channel)
    let capabilities =
      registration.capabilities.isEmpty
      ? nil : HelperCapabilityReport(wire: registration.capabilities)
    if let socketServes = connections.register(
      process, version: registration.protocolVersion, capabilities: capabilities, on: key)
    {
      // The helper names a different app from the one its socket serves. Nothing is
      // registered, the registration is not announced, and the connection is closed:
      // routing on that name would hand it the other app's actions.
      logger.error(
        "Helper registered as a different app from the one its socket serves; closing it",
        metadata: [
          "process": .string(process.rawValue), "socket": .string(socketServes.rawValue),
        ])
      refuse(
        channel, host: process,
        reason: "it arrived on the socket that serves \(socketServes.rawValue)")
      return
    }
    // What the helper found it can do rides along, because the registration is the only
    // place it is ever seen: a capability unresolved here is a feature its gate refuses.
    var metadata: Logger.Metadata = ["process": .string(process.rawValue)]
    if let capabilities {
      let resolved = capabilities.resolved.filter(\.value).count
      metadata["capabilities"] = .string("\(resolved)/\(capabilities.resolved.count)")
      let unresolved = capabilities.resolved.filter { !$0.value }.map(\.key.rawValue).sorted()
      if !unresolved.isEmpty {
        metadata["unresolved"] = .string(unresolved.joined(separator: ","))
      }
    }
    logger.info("Helper registered", metadata: metadata)
    noteMissingSelectors(registration.missingSelectors, on: key)
    for continuation in subscribers.values {
      continuation.yield(
        .helperRegistered(
          host: process, protocolVersion: registration.protocolVersion,
          eventRung: registration.eventRung))
    }
  }

  /// Announces one unsolicited event to every subscriber, or logs why it cannot.
  private func announce(name: String, fields: [String: WireJSON]) {
    guard let known = HelperEventName(rawValue: name) else {
      logger.debug("Unhandled helper event", metadata: ["event": .string(name)])
      return
    }
    let event: PrivateAPIEvent?
    do {
      event = HelperEventDecoder.decode(try HelperEvent(name: known, fields: fields))
    } catch {
      // A helper from another build. An unsolicited frame has nobody waiting on it, so
      // dropping it and saying so is all there is to do.
      logger.warning(
        "Helper event could not be read; dropping it",
        metadata: ["event": .string(name), "error": .string(Redaction.error(error))])
      return
    }
    guard let event else { return }
    for continuation in subscribers.values {
      continuation.yield(event)
    }
  }

  /// Records what the helper on `key` reports having met that its macOS lacks, from its
  /// `ping` or a `heartbeat` reply: each entry logged once, and the list announced when it
  /// grew, so the runtime republishes the state a screen draws.
  ///
  /// A warning, because a miss is a field answering its default where a value was expected:
  /// a renamed getter's reads are plausible and wrong, and this line is the only place that
  /// says so. Names only: a class and a selector, never a value the read would have made.
  func noteMissingSelectors(_ report: HelperMissingSelectorReport, on key: ObjectIdentifier) {
    guard let (process, added) = connections.noteMissing(report, on: key) else { return }
    for entry in added where loggedMisses.insert("\(process.rawValue) \(entry)").inserted {
      logger.warning(
        "The helper read a selector this macOS does not have; the field it supplies answers its default",
        metadata: [
          "process": .string(process.rawValue),
          "class": .string(entry.className),
          "selector": .string(entry.selector ?? "(class)"),
        ])
    }
    for continuation in subscribers.values {
      continuation.yield(.helperSelectorsMissing(host: process, selectors: report.selectors))
    }
  }

  /// Closes a connection whose registration was refused, and says so to every subscriber.
  ///
  /// Announced as `helperRefused` rather than left to the log, because a refused helper
  /// looks exactly like one that never arrived: every Private API route answers that the
  /// helper is not connected, and only the announcement lets the runtime tell the person why.
  private func refuse(_ channel: any Channel, host: HelperHost?, reason: String) {
    for continuation in subscribers.values {
      continuation.yield(.helperRefused(host: host, reason: reason))
    }
    channel.close(promise: nil)
  }

  /// A frame that did not decode. When it was a REPLY, its caller is failed now.
  ///
  /// Dropping it is the failure this prevents: the request it answered stays pending, and
  /// its caller waits out the action's whole budget (`HelperActionBudget`) for a reply that has
  /// already arrived and been thrown away. When the transaction id can still be read, that
  /// request fails at once with `protocolMismatch`, which is what an unreadable reply from
  /// our own helper is: a server and a helper that do not agree on the protocol. Anything
  /// else (an event, or bytes with no id in them) has no caller to tell and is logged.
  fileprivate func undecodable(_ frame: Data) async {
    guard let transactionId = Self.recoverTransactionId(from: frame) else {
      logger.warning(
        "Undecodable frame from helper", metadata: ["bytes": .stringConvertible(frame.count)])
      return
    }
    logger.warning(
      "Undecodable reply from helper; failing its request",
      metadata: [
        "tx": .string(String(transactionId.prefix(8))),
        "bytes": .stringConvertible(frame.count),
      ])
    let error = PrivateAPIError.protocolMismatch("the helper's reply could not be decoded")
    await transactions.fail(id: transactionId, with: error)
  }

  /// The transaction id in a frame that did not decode as a `HelperProtocol.Reply`, or nil.
  ///
  /// Two attempts, because a frame fails to decode in two ways. Valid JSON whose values do
  /// not fit (`HelperProtocol.Reply` decodes every value as `WireJSON`) still parses as an object,
  /// and the id is a key in it. A frame that is not JSON at all (cut short, or not UTF-8)
  /// still carries the id as written if the writer got that far, so its text is searched
  /// for the key and its string value.
  static func recoverTransactionId(from frame: Data) -> String? {
    let key = WireKey.transactionId.rawValue
    if let object = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] {
      guard let id = object[key] as? String, !id.isEmpty else { return nil }
      return id
    }
    let text = String(decoding: frame, as: UTF8.self)
    // `"<key>"`, a colon, then a quoted string with no escapes in it: a UUID's alphabet.
    let pattern =
      "\"" + NSRegularExpression.escapedPattern(for: key) + #""\s*:\s*"([^"\\]+)""#
    guard let expression = try? NSRegularExpression(pattern: pattern),
      let match = expression.firstMatch(
        in: text, range: NSRange(text.startIndex..., in: text)),
      let range = Range(match.range(at: 1), in: text)
    else { return nil }
    return String(text[range])
  }
}

/// The helper socket's framing on the event loop, through the contract's own decoder
/// (`HelperFraming`), the one the helper's socket client frames with.
final class LengthPrefixedFrameHandler: ChannelInboundHandler, @unchecked Sendable {
  typealias InboundIn = ByteBuffer

  private var decoder = HelperFraming.Decoder()
  private let onFrame: @Sendable (Data, any Channel) -> Void
  private let onClose: @Sendable (any Channel) -> Void
  private let logger: Logger

  init(
    onFrame: @escaping @Sendable (Data, any Channel) -> Void,
    onClose: @escaping @Sendable (any Channel) -> Void,
    logger: Logger
  ) {
    self.onFrame = onFrame
    self.onClose = onClose
    self.logger = logger
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    var incoming = unwrapInboundIn(data)
    decoder.append(incoming.readBytes(length: incoming.readableBytes) ?? [])
    do {
      while let frame = try decoder.next() {
        onFrame(frame, context.channel)
      }
    } catch {
      logger.error(
        "Helper announced an oversized frame; closing the connection",
        metadata: ["error": .string(Redaction.error(error))])
      context.close(promise: nil)
    }
  }

  func channelInactive(context: ChannelHandlerContext) {
    onClose(context.channel)
    context.fireChannelInactive()
  }

  func errorCaught(context: ChannelHandlerContext, error: any Error) {
    logger.debug("Helper socket error", metadata: ["error": .string(Redaction.error(error))])
    context.close(promise: nil)
  }
}
