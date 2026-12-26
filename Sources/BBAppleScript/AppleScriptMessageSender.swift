//  AppleScriptMessageSender
//  The send path that works with SIP enabled.
//
//  This is not a degraded mode. Most users will never disable SIP, so this is the
//  configuration the majority actually run, and it is proven before the Private API path is
//  built. See `docs/agents/imessage.md`.

import BBCore
import BBDiagnostics
import Foundation
import Logging

public enum MessageSendError: BBError, Equatable, CustomStringConvertible {
  /// Neither text nor an attachment. The current server returns null here rather than
  /// scripting a no-op.
  case nothingToSend
  case invalidChatGUID(String)
  /// The one-to-one fallback cannot address a group.
  case cannotFallbackForGroupChat(String)
  case attachmentMissing(path: String)
  case automationNotPermitted
  case messagesNotRunning
  case scriptFailed(number: Int, message: String)
  /// No spelling of the GUID resolved to a chat Messages knows about.
  ///
  /// Distinct from `scriptFailed` on purpose. `ChatGUID.matchPlan()` tries the GUID as given
  /// and then the other spellings that may answer for it, so surfacing the last attempt's
  /// raw AppleScript error told the user their `iMessage;-;…` request had failed as
  /// `RCS;-;…`, which reads
  /// as the server having picked RCS rather than as "this chat does not exist".
  case chatNotFound(guid: String, attempted: [String])
  /// The request named a service (`SMS;-;…`) and the chat Messages resolved is on another.
  ///
  /// Refused rather than sent: Messages can hold an address's iMessage and SMS
  /// conversations as one chat, and sending through it would deliver an SMS request as an
  /// iMessage, which the person asked not to happen.
  case serviceUnavailable(guid: String, service: MessagingService)
  /// Messages did not confirm the send in time. It may still have gone; see
  /// `AppleScriptError.timedOut`.
  case timedOut

  /// What the user is shown.
  ///
  /// Without this the HTTP layer renders the enum case: a real response was
  /// `scriptFailed(number: -1728, message: "Messages got an error: Can\u2019t get chat id
  /// \"RCS;-;…\"")`, which is a Swift value, an AppleScript error number and a misleading
  /// service prefix in one string, and tells the reader nothing they can act on.
  public var description: String {
    switch self {
    case .nothingToSend:
      "A message needs text or an attachment."
    case .invalidChatGUID(let guid):
      // The hint is the same one `PrivateAPIErrorBridge.noSuchChat` gives on the helper
      // side, deliberately worded alike: the two backends fail the same mangled request,
      // and a reader who sees one sentence here and a different one there has to work out
      // whether they are the same problem. Kept short; the long version is in
      // `docs/api/README.md` § Multipart uploads.
      "\(guid) is not a valid chat identifier. Expected `service;-;address` or "
        + "`service;+;chat…`; a GUID cut short at a `;` usually means the tool that sent it "
        + "read the semicolon as a separator (`curl -F` does; use `--form-string`)."
    case .cannotFallbackForGroupChat(let guid):
      "\(guid) is a group chat, and a group cannot be addressed by participant. "
        + "Send to the chat itself."
    case .attachmentMissing(let path):
      "No file exists at \(path)."
    case .automationNotPermitted:
      "This server is not allowed to control Messages. Grant it Automation access in "
        + "System Settings › Privacy & Security › Automation."
    case .messagesNotRunning:
      "Messages is not running."
    case .chatNotFound(let guid, let attempted):
      "Messages has no chat matching \(guid). Tried \(attempted.count) "
        + "identifier spelling\(attempted.count == 1 ? "" : "s"); the chat may not "
        + "exist yet, in which case send to the address instead."
    case .serviceUnavailable(let guid, let service):
      "\(guid) asks for \(service.rawValue), and Messages holds this conversation on another "
        + "service, so nothing was sent. \(service.rawValue) needs Text Message Forwarding "
        + "from an iPhone; to send on whatever service Messages chooses, use the chat's "
        + "iMessage GUID."
    case .scriptFailed(let number, let message):
      // The AppleScript error number is kept: it is the one thing that makes an
      // unfamiliar failure searchable.
      "Messages refused the request (AppleScript error \(number)): \(message)"
    case .timedOut:
      "Messages did not confirm the send in time. It may still have been sent, so check "
        + "the conversation before sending it again."
    }
  }

  /// The AppleScript error number for "no such object": `chat id …` naming a chat this
  /// Messages does not have. The one failure another spelling of the GUID can cure.
  ///
  /// A real response for a missing chat carried exactly this:
  /// `scriptFailed(number: -1728, message: "Messages got an error: Can't get chat id …")`.
  static let noSuchObject = -1728

  init(_ error: AppleScriptError) {
    switch error {
    case .notPermitted: self = .automationNotPermitted
    case .targetNotRunning: self = .messagesNotRunning
    case .timedOut: self = .timedOut
    case .executionFailed(let number, let message):
      self = .scriptFailed(number: number, message: message)
    case .compilationFailed(let message):
      self = .scriptFailed(number: 0, message: message)
    }
  }
}

/// Sends through Messages.app via compiled AppleScript.
public actor AppleScriptMessageSender {

  private let runner: any AppleScriptRunning
  private let formatter: AddressFormatter
  private let logger: Logger
  /// Resolved once: the local Messages dictionary decides whether the script can name RCS.
  private let scriptSource: String
  private let supportedServices: Set<MessagingService>

  /// - Parameter runner: required, because `AppleScriptRunner` really sends. A default would
  ///   let a test that names no sender put a send through Messages.
  public init(
    runner: any AppleScriptRunning,
    formatter: AddressFormatter = .shared,
    logger: Logger = Logger(label: "bluebubbles.applescript.send")
  ) {
    let services = MessagesScripts.supportedServices()
    self.runner = runner
    self.formatter = formatter
    self.logger = logger
    self.supportedServices = Set(services)
    self.scriptSource = MessagesScripts.source(services: services)
  }

  init(
    runner: any AppleScriptRunning,
    supportedServices: [MessagingService],
    formatter: AddressFormatter = .shared,
    logger: Logger = Logger(label: "bluebubbles.applescript.send")
  ) {
    self.runner = runner
    self.formatter = formatter
    self.logger = logger
    self.supportedServices = Set(supportedServices)
    self.scriptSource = MessagesScripts.source(services: supportedServices)
  }

  /// Sends to an existing chat.
  ///
  /// The GUID is normalized twice over: the address half into the form Messages stored, and
  /// the service prefix into whatever the local Messages accepts. On macOS 26 that prefix
  /// is `any`, and a client-supplied `iMessage;-;…` would otherwise miss; see ChatGUID.
  ///
  /// An `SMS;` or `RCS;` GUID is sent on that service or refused with
  /// `MessageSendError.serviceUnavailable`; an `iMessage;` one goes out on whatever service
  /// Messages holds the chat on, which is its own fallback.
  @discardableResult
  public func send(
    chatGUID rawGUID: String,
    text: String? = nil,
    attachmentPath: String? = nil
  ) async throws -> String {
    let message = text ?? ""
    let attachment = attachmentPath ?? ""
    guard !message.isEmpty || !attachment.isEmpty else { throw MessageSendError.nothingToSend }
    try validateAttachment(attachment)

    guard let parsed = ChatGUID(rawGUID) else {
      throw MessageSendError.invalidChatGUID(rawGUID)
    }
    let normalized = normalize(parsed)
    let required = normalized.requiredService

    // Tried in the order `ChatGUID.matchPlan()` gives. On a macOS 26 database only the
    // `any` spelling resolves; on an older one only the service spelling does. Trying both
    // means one build works on every supported release, and the cost of a miss is one
    // failed script call. An `SMS;` request is never tried as `iMessage;`: the plan holds
    // only the spellings that may answer for it, and the script refuses a chat whose
    // account is on another service, because a chat found under the SMS spelling can still
    // be one Messages sends as iMessage.
    //
    // ONLY a missing chat moves on to the next spelling. Every other failure is reported
    // as itself, on the attempt that produced it: retrying cannot cure a refusal that is
    // not about the GUID, and a timeout is worse than that, because the send may have gone
    // through and only the reply was lost, so a second attempt is a second message.
    //
    // When every spelling misses, the error reported names the GUID the caller asked for.
    // Reporting the last candidate instead is actively misleading: asking for
    // `iMessage;-;someone` and being told `Can't get chat id "RCS;-;someone"` reads as
    // though the server chose RCS, when in fact every spelling was tried and none matched.
    var attempted: [String] = []
    for candidate in normalized.matchPlan().inOrder {
      attempted.append(candidate)
      do {
        _ = try await runner.run(
          key: MessagesScripts.cacheKey,
          source: scriptSource,
          handler: MessagesScripts.sendToChat,
          arguments: [
            .string(candidate), .string(required?.rawValue ?? ""),
            .string(message), .path(attachment),
          ],
          target: "Messages",
          timeout: Self.sendTimeout
        )
        if attempted.count > 1 {
          // Worth a line: it means this database spells the GUID differently from the
          // client, and every send is paying for the misses before this one.
          logger.debug(
            "Chat resolved under a different service prefix",
            metadata: [
              "attempts": .stringConvertible(attempted.count),
              "chat": .string(Redaction.chatGUID(candidate)),
            ])
        }
        return candidate
      } catch let error as AppleScriptError {
        // Terminal, like every failure but a miss: the chat exists and is on the wrong
        // service, and another spelling of the same GUID finds the same chat.
        if case .executionFailed(MessagesScripts.serviceMismatchError, _) = error, let required {
          throw MessageSendError.serviceUnavailable(guid: rawGUID, service: required)
        }
        guard case .executionFailed(MessageSendError.noSuchObject, _) = error else {
          throw MessageSendError(error)
        }
      }
    }
    // No spelling to try at all: the GUID itself is the problem.
    guard !attempted.isEmpty else { throw MessageSendError.invalidChatGUID(rawGUID) }
    logger.debug(
      "No spelling of the chat GUID resolved",
      metadata: ["attempts": .stringConvertible(attempted.count)])

    // Every spelling named a chat this Messages does not have, so say that, and say what
    // was tried.
    throw MessageSendError.chatNotFound(guid: rawGUID, attempted: attempted)
  }

  /// How long one send is waited on.
  ///
  /// A send Messages accepts finishes in seconds, the attachment path's deliberate one-second
  /// `delay` included; a minute is far past that and well short of leaving a client's request
  /// open indefinitely. Past it the send is reported as `timedOut`, never retried.
  static let sendTimeout = Duration.seconds(60)

  /// Sends directly to an address, for a one-to-one chat that may not exist yet.
  @discardableResult
  package func send(
    address: String,
    service: MessagingService = .iMessage,
    text: String? = nil,
    attachmentPath: String? = nil
  ) async throws -> String {
    let message = text ?? ""
    let attachment = attachmentPath ?? ""
    guard !message.isEmpty || !attachment.isEmpty else { throw MessageSendError.nothingToSend }
    try validateAttachment(attachment)

    // Refuse an explicit non-iMessage service (such as RCS on macOS < 26) that the local
    // Messages dictionary does not define, rather than falling through to `iMessage` in
    // `bbAccountForService`.
    guard service == .iMessage || supportedServices.contains(service) else {
      throw MessageSendError.serviceUnavailable(
        guid: "\(service.rawValue);-;\(address)", service: service)
    }

    // Checked on the RAW address, before formatting. Slugifying strips everything that
    // is not a digit or `+`, so `chat000000000000000001` becomes a run of digits and the
    // prefix test silently stops matching, which sends a group identifier down the
    // one-to-one path and blocks in AppleScript instead of failing here.
    guard !address.lowercased().hasPrefix("chat") else {
      throw MessageSendError.cannotFallbackForGroupChat(address)
    }
    let formatted = formatter.iMessageFormat(address)

    do {
      _ = try await runner.run(
        key: MessagesScripts.cacheKey,
        source: scriptSource,
        handler: MessagesScripts.sendToParticipant,
        arguments: [
          .string(formatted), .string(service.rawValue),
          .string(message), .path(attachment),
        ],
        target: "Messages",
        timeout: Self.sendTimeout
      )
      return formatted
    } catch let error as AppleScriptError {
      throw MessageSendError(error)
    }
  }

  /// Normalizes the address half. Group identifiers are opaque and left alone.
  private func normalize(_ guid: ChatGUID) -> ChatGUID {
    guard !guid.isGroup else { return guid }
    return ChatGUID(
      servicePrefix: guid.servicePrefix,
      separator: guid.separator,
      address: formatter.iMessageFormat(guid.address)
    )
  }

  /// Checked here rather than in AppleScript: `as POSIX file` on a missing path fails with
  /// an opaque -43, which tells the user nothing about which file was missing.
  private func validateAttachment(_ path: String) throws {
    guard !path.isEmpty else { return }
    guard FileManager.default.fileExists(atPath: path) else {
      throw MessageSendError.attachmentMissing(path: path)
    }
  }
}

extension MessageSendError {
  package var code: String {
    switch self {
    case .nothingToSend: "applescript.nothing_to_send"
    case .invalidChatGUID: "applescript.invalid_chat_guid"
    case .cannotFallbackForGroupChat: "applescript.no_group_fallback"
    case .attachmentMissing: "applescript.attachment_missing"
    case .automationNotPermitted: "applescript.automation_not_permitted"
    case .messagesNotRunning: "applescript.messages_not_running"
    case .scriptFailed: "applescript.script_failed"
    case .chatNotFound: "applescript.chat_not_found"
    case .serviceUnavailable: "applescript.service_unavailable"
    case .timedOut: "applescript.send_timed_out"
    }
  }

  package var domain: Subsystem { .messaging }

  package var title: String { "Could not send the message" }

  package var body: String { description }
}
