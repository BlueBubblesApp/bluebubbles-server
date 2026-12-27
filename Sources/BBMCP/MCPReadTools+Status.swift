//  MCPReadTools+Status
//  `get_server_status`: what this server can do for the token that asks, right now.

import BBCore
import Foundation

extension MCPReadTools {

  package static let getServerStatus = MCPTool(
    name: "get_server_status",
    title: "Server Status",
    description: "Reports what this BlueBubbles server can do for you right now, and the "
      + "Mac's current time and time zone, which schedule_message's send_at is reckoned "
      + "from: whether message search covers recent messages, whether the Private API is connected, what this "
      + "access token is allowed to do, and how much of its hourly read, image and send "
      + "budgets is left.",
    inputSchema: MCPSchema.object([:]),
    outputSchema: MCPSchema.object(
      [
        "server_version": MCPSchema.string("The BlueBubbles server's version."),
        "macos_version": MCPSchema.string("The macOS version the server runs on."),
        "local_time": MCPSchema.string(
          "The Mac's current date and time, with its UTC offset, in its own time zone."),
        "time_zone": MCPSchema.string(
          "The Mac's time zone, as an IANA name such as America/New_York."),
        "search_covers_recent_messages": MCPSchema.boolean(
          "False when the message search index is off or still building, in which case "
            + "search_messages misses most recent messages."),
        "private_api_connected": MCPSchema.boolean(
          "Whether the Private API is connected. Reactions, replies, effects, formatting, "
            + "edits, unsending, polls and managing chats need it; plain text and files do not."),
        "permissions": MCPSchema.object(
          [
            "read_messages": MCPSchema.boolean("May list chats and read and search messages."),
            "look_up_contacts": MCPSchema.boolean("May look up contacts."),
            "view_attachments": MCPSchema.boolean(
              "May see the pictures attached to messages with get_attachment, and have any "
                + "attached file with save_attachment."),
            "send_messages": MCPSchema.boolean(
              "Holds the grant to send messages. Sending also has to be switched on, which "
                + "send_budget.sending_enabled reports."),
            "manage_chats": MCPSchema.boolean(
              "May start chats, manage groups and chats, and make FaceTime links. That also "
                + "needs sending switched on."),
          ],
          required: [
            "read_messages", "look_up_contacts", "view_attachments", "send_messages",
            "manage_chats",
          ]),
        "subscription": MCPSchema.object(
          [
            "active": MCPSchema.boolean("Whether a paid plan is in effect on this server."),
            "tools_needing_one": MCPSchema.array(
              "The tools that are refused without one.", of: MCPSchema.string("A tool.")),
          ], required: ["active", "tools_needing_one"]),
        "attachment_folder": MCPSchema.nullableString(
          "The folder on the server's Mac a file must be in for send_attachment, and where "
            + "save_attachment puts one. Null when this token can do neither."),
        "read_budget": MCPSchema.object(
          [
            "messages_per_hour": .object(["type": .string("integer")]),
            "remaining": .object(["type": .string("integer")]),
          ], required: ["messages_per_hour", "remaining"]),
        "image_budget": MCPSchema.object(
          [
            "images_per_hour": .object([
              "type": .string("integer"),
              "description": .string("Pictures viewed and files saved count together."),
            ]),
            "remaining": .object(["type": .string("integer")]),
          ], required: ["images_per_hour", "remaining"]),
        "send_budget": MCPSchema.object(
          [
            "sending_enabled": MCPSchema.boolean(
              "Whether sending is switched on for this server at all."),
            "sends_per_hour": .object(["type": .string("integer")]),
            "remaining": .object([
              "type": .string("integer"),
              "description": .string(
                "How many messages, files, reactions and other changes this token may still send this hour. Zero "
                  + "while sending is switched off or the token lacks the grant."),
            ]),
          ], required: ["sending_enabled", "sends_per_hour", "remaining"]),
      ],
      required: [
        "server_version", "macos_version", "local_time", "time_zone",
        "search_covers_recent_messages",
        "private_api_connected", "permissions", "subscription", "attachment_folder", "read_budget",
        "image_budget",
        "send_budget",
      ]),
    annotations: .read,
    grant: .read,
    reference: "The server version, the macOS version, the Mac's current time and time zone "
      + "(a person's \"tomorrow at 9\" is the Mac's, and a model does not know where that is), "
      + "whether search covers recent messages, "
      + "whether the Private API is connected, whether a subscription is in effect and which "
      + "tools need one, what this token may do, the folder it may send files from, and what is left of "
      + "its read budget, its image budget and its send budget. Nothing about how to reach "
      + "the server"
  ) { _, context in
    let status = await context.data.status()
    let license = await context.subscription.status()
    let grants = context.caller.grants
    let remaining = await context.readBudget.remaining(for: context.caller.clientID)
    let images = await context.imageBudget.remaining(for: context.caller.clientID)
    let sends = await context.sending.budget(for: context.caller)
    let folder =
      grants.isDisjoint(with: [.send, .attachments])
      ? nil : await context.sending.target.outgoingFolder()
    return MCPToolOutput(
      structured: .object([
        "server_version": .string(status.serverVersion),
        "macos_version": .string(status.macOSVersion),
        "local_time": .string(MCPSendTools.localTimestamp(context.clock.now)),
        "time_zone": .string(TimeZone.current.identifier),
        "search_covers_recent_messages": .bool(status.searchIndexReady),
        "private_api_connected": .bool(status.privateAPIConnected),
        "permissions": .object([
          "read_messages": .bool(grants.contains(.read)),
          "look_up_contacts": .bool(grants.contains(.contacts)),
          "view_attachments": .bool(grants.contains(.attachments)),
          "send_messages": .bool(grants.contains(.send)),
          "manage_chats": .bool(grants.contains(.chats)),
        ]),
        "subscription": .object([
          // No license to judge by means nothing is gated, which to a model is a plan in effect.
          "active": .bool(license.map { $0.tier != nil } ?? true),
          "tools_needing_one": .array(
            context.paidTools.map { .string($0) }),
        ]),
        "attachment_folder": folder.map { .string($0) } ?? .null,
        "read_budget": .object([
          "messages_per_hour": .int(context.readBudget.limit),
          "remaining": .int(remaining),
        ]),
        "image_budget": .object([
          "images_per_hour": .int(context.imageBudget.limit),
          "remaining": .int(images),
        ]),
        "send_budget": .object([
          "sending_enabled": .bool(await context.sending.isSendingAllowed()),
          "sends_per_hour": .int(sends.perHour),
          "remaining": .int(sends.remaining),
        ]),
      ]))
  }
}
