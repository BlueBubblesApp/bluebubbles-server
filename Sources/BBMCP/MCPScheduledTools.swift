//  MCPScheduledTools
//  The messages waiting to be sent later: listing them, and canceling one.
//
//  They are the server's scheduled messages and Apple's Send Later ones, whoever made them, so
//  an assistant can answer "what have I got scheduled" in one call. A token
//  kept to some chats sees only those chats' messages. Canceling is not held to the rate
//  limit: it stops a send, and a limit that let one go out would be backwards.

import BBCore
import BBInterfaces
import Foundation

package struct MCPScheduledMessage: Sendable, Equatable {
  package let id: String
  package let chatID: String
  package let text: String
  package let dueAt: Date
  package let scheduler: MCPScheduler
  package let repeats: ScheduleInterface.Repeats?

  package init(
    id: String, chatID: String, text: String, dueAt: Date, scheduler: MCPScheduler = .server,
    repeats: ScheduleInterface.Repeats? = nil
  ) {
    self.repeats = repeats
    self.scheduler = scheduler
    self.id = id
    self.chatID = chatID
    self.text = text
    self.dueAt = dueAt
  }
}

/// What is waiting to be sent.
package struct MCPScheduledMessages: Sendable, Equatable {
  package let messages: [MCPScheduledMessage]
  /// Whether Send Later could be asked. False on a Mac or a plan without it, where a message
  /// scheduled in Messages itself is not known of.
  package let includesSendLater: Bool

  package init(_ messages: [MCPScheduledMessage], includesSendLater: Bool) {
    self.messages = messages
    self.includesSendLater = includesSendLater
  }
}

package enum MCPScheduledTools {

  static let listLimit = 50

  package static let listScheduledMessages = MCPTool(
    name: "list_scheduled_messages",
    title: "Scheduled Messages",
    description: "Returns the messages waiting to be sent later, whoever scheduled them, "
      + "soonest first, at most 50: the ones BlueBubbles holds and, when "
      + "includes_send_later is true, the ones Apple's Send Later holds.",
    inputSchema: MCPSchema.object([:]),
    outputSchema: MCPSchema.object(
      [
        "scheduled_messages": MCPSchema.array(
          "Soonest first.",
          of: MCPSchema.object(
            [
              "scheduled_message_id": MCPSchema.string(
                "Identifies it to cancel_scheduled_message."),
              "chat_id": MCPSchema.string("The chat it will be sent to."),
              "text": MCPSchema.string("What it will say."),
              "scheduled_with": MCPScheduler.schema,
              "scheduled_for": MCPSchema.string("When, as an ISO 8601 timestamp."),
              "scheduled_for_local": MCPSchema.string("The same time in the Mac's time zone."),
            ].merging(MCPRepetition.output) { $1 },
            required: [
              "scheduled_message_id", "chat_id", "text", "scheduled_with", "scheduled_for",
              "scheduled_for_local",
            ] + MCPRepetition.output.keys.sorted())),
        "includes_send_later": MCPSchema.boolean(
          "Whether Apple's Send Later was looked in. When false, a message scheduled in "
            + "Messages itself may be waiting and is not listed."),
      ], required: ["scheduled_messages", "includes_send_later"]),
    annotations: .read,
    grant: .read,
    reference: "The messages waiting to be sent later, whoever scheduled them, soonest first, "
      + "at most 50. Those Send Later holds are among them where this server can use Send Later, "
      + "which `includes_send_later` says"
  ) { _, context in
    let found = try await context.data.scheduledMessages()
    let waiting = found.messages.prefix(listLimit)
    return MCPToolOutput(
      structured: .object([
        "scheduled_messages": .array(
          waiting.map {
            .object(
              MCPRepetition.values($0.repeats).merging([
                "scheduled_message_id": .string($0.id), "chat_id": .string($0.chatID),
                "text": .string(
                  MCPTextSanitizer.bounded($0.text, limit: MCPTextSanitizer.messageLimit).text),
                "scheduled_with": .string($0.scheduler.rawValue),
                "scheduled_for": .string(ISO8601Timestamp.string(from: $0.dueAt)),
                "scheduled_for_local": .string(MCPSendTools.localTimestamp($0.dueAt)),
              ]) { $1 })
          }),
        "includes_send_later": .bool(found.includesSendLater),
      ]), resultCount: waiting.count)
  }

  package static let cancelScheduledMessage = MCPSendingTool(
    name: "cancel_scheduled_message",
    title: "Cancel Scheduled Message",
    description: "Cancels a message that is waiting to be sent later, so it is never sent. "
      + "Canceling a repeating one ends the series. "
      + "Takes both ids from list_scheduled_messages.",
    inputSchema: MCPSchema.object(
      [
        "chat_id": MCPSchema.string("The chat it would be sent to."),
        "scheduled_message_id": MCPSchema.string("The scheduled message."),
      ], required: ["chat_id", "scheduled_message_id"]),
    outputSchema: MCPSchema.object(
      [
        "scheduled_message_id": MCPSchema.string("The message that was canceled."),
        "canceled": MCPSchema.boolean("Always true: anything else is an error."),
      ], required: ["scheduled_message_id", "canceled"]),
    annotations: .removal,
    reference: "Cancels a message that is waiting to be sent later. Not held to the rate limit",
    isMetered: false,
    content: { call, chat in
      let id = try call.arguments.requiredString(
        "scheduled_message_id", length: MCPSendTools.identifierLimit)
      guard try await call.target.isScheduled(id, in: chat) else {
        throw MCPToolFailure(
          "No message with that scheduled_message_id is waiting in this chat. It may "
            + "have been sent already.")
      }
      return id
    },
    send: { try await $0.target.cancelScheduled($1, inChat: $0.chatID) },
    result: { outcome, _ in
      MCPToolOutput(
        structured: .object([
          "scheduled_message_id": outcome.message.id.map { .string($0) } ?? .null,
          "canceled": .bool(true),
        ]),
        resultCount: 1)
    }
  ).tool
}
