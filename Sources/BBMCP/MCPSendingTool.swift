//  MCPSendingTool
//  How a tool that sends or changes something is built, so each one states only what is its
//  own: its words, its arguments, what it hands Messages and what it answers.
//
//  What is the same for all of them is here and nowhere else. Each is refused for every caller
//  while Allow Sending is off and listed only while it is on, and each that acts in an existing
//  chat reads `chat_id` and goes through `MCPSendGate.perform` under its own name. A tool that
//  built these by hand could leave the switch out, or give the gate another tool's name, and
//  still work.

import BBCore
import BBLicenseModel
import Foundation

/// One call to a tool that acts in an existing chat.
struct MCPSendCall: Sendable {
  let arguments: MCPArguments
  /// The `chat_id` as the call gave it, which is what is sent to.
  let chatID: String
  let context: MCPToolContext

  var target: any MCPSendTarget { context.sending.target }
  var now: Date { context.sending.clock.now }
}

/// A tool Allow Sending governs. A value rather than a function over `MCPTool`'s fields, so a
/// tool is written as its fields and the ones it leaves out have one default.
struct MCPGovernedTool {
  let name: String
  let title: String
  let description: String
  let inputSchema: JSONValue
  var outputSchema = MCPSendTools.output
  let annotations: MCPTool.Annotations
  var grant = MCPGrant.send
  var feature: PaidFeature?
  let reference: String
  /// What it needs besides that switch to be listed.
  var isAvailable: @Sendable (MCPToolContext) async -> Bool = { _ in true }
  let run: @Sendable (MCPArguments, MCPToolContext) async throws -> MCPToolOutput

  var tool: MCPTool {
    let isAvailable = isAvailable
    return MCPTool(
      name: name, title: title, description: description, inputSchema: inputSchema,
      outputSchema: outputSchema, annotations: annotations, grant: grant, feature: feature,
      reference: reference,
      admission: { await $0.sending.admission() },
      isListed: { context in
        guard await context.sending.isSendingAllowed() else { return false }
        return await isAvailable(context)
      },
      run: run)
  }
}

/// A tool that acts in the existing chat its `chat_id` names.
///
/// What `content`, `send`, `expected`, `isMetered` and `isAnnounced` decide is
/// `MCPSendGate.Request`'s.
struct MCPSendingTool<Content: Sendable> {
  let name: String
  let title: String
  let description: String
  let inputSchema: JSONValue
  var outputSchema = MCPSendTools.output
  let annotations: MCPTool.Annotations
  var grant = MCPGrant.send
  var feature: PaidFeature?
  let reference: String
  var isMetered = true
  var isAnnounced = true
  /// What it needs besides Allow Sending to be listed.
  var isAvailable: @Sendable (MCPToolContext) async -> Bool = { _ in true }
  let content: @Sendable (MCPSendCall, MCPChatReference) async throws -> Content
  let send: @Sendable (MCPSendCall, Content) async throws -> MCPSentMessage
  var expected: @Sendable (Content, MCPChatReference) -> MCPExpectedSend? = { _, _ in nil }
  /// What the tool answers, given what was sent and the `chat_id`.
  var result: @Sendable (MCPSendGate.Outcome, String) -> MCPToolOutput = {
    MCPSendTools.result($0, chatID: $1)
  }

  var tool: MCPTool {
    let (name, content, send, expected) = (name, content, send, expected)
    let (isMetered, isAnnounced, result) = (isMetered, isAnnounced, result)
    return MCPGovernedTool(
      name: name, title: title, description: description, inputSchema: inputSchema,
      outputSchema: outputSchema, annotations: annotations, grant: grant, feature: feature,
      reference: reference, isAvailable: isAvailable,
      run: { arguments, context in
        let call = MCPSendCall(
          arguments: arguments,
          chatID: try arguments.requiredString("chat_id", length: MCPSendTools.identifierLimit),
          context: context)
        let outcome = try await context.sending.perform(
          MCPSendGate.Request(
            tool: name, chatID: call.chatID, arguments: arguments,
            content: { try await content(call, $0) },
            send: { sent, _ in try await send(call, sent) },
            expected: expected, isMetered: isMetered, isAnnounced: isAnnounced),
          caller: context.caller)
        return result(outcome, call.chatID)
      }
    ).tool
  }
}
