//  MCPChatTools
//  The tools that start a chat and manage the ones there are: who is in a group, its name,
//  and whether a chat is read, pinned or muted. And one that makes a FaceTime link.
//
//  **They sit behind a grant of their own**, `MCPGrant.chats`, off on every token unless
//  chosen, because two of them reach somebody new: `start_chat` and `add_person_to_group` are
//  the only tools that take an address. The send grant alone never reaches past the chats
//  that exist. Allow Sending still governs all of them, and each meets `MCPSendGate`.
//
//  **Starting a chat is also a send**, so it needs the send grant as well, and a token with a
//  list of chats may not do it. Adding a person to a group on that list is allowed: the person
//  chose both the grant and the group.
//
//  **An address is a full one.** A number without its country code is refused rather than
//  completed, because a wrong guess texts a stranger.
//
//  Not here: leaving a group and deleting a chat, which their owner cannot undo.

import BBCore
import BBLicenseModel
import Foundation

package enum MCPChatTools {

  /// How many people one `start_chat` may name.
  package static let peopleLimit = 10
  static let addressLimit = 3...254
  static let nameLimit = 1...100

  private static let address =
    "An email address, or a phone number with its country code, such as +12025550143."

  // MARK: - start_chat

  package static let startChat = MCPGovernedTool(
    name: "start_chat",
    title: "Start Chat",
    description: "Texts someone there is no chat with yet, or several people as a new group, as "
      + "the person whose Mac this is. The message goes to real people and cannot be taken "
      + "back, so be sure of the address: find_contact gives a contact's, and if there is more "
      + "than one, ask which. If a chat with exactly these people exists it is used. Prefer "
      + "send_message when list_chats already shows the chat. Returns the chat_id.",
    inputSchema: MCPSchema.object(
      [
        "addresses": MCPSchema.array(
          "Who to text, 1 to \(peopleLimit) people. " + address, of: MCPSchema.string(address)),
        "text": MCPSchema.string("The first message.", length: 1...MCPSendTools.textLimit),
        "service": .object([
          "type": .string("string"), "enum": .array([.string("iMessage"), .string("SMS")]),
          "description": .string(
            "Leave this out: the server works out which one reaches these people. Set it only "
              + "when the person you are working for asked for one. SMS needs their iPhone to "
              + "forward texts to this Mac."),
        ]),
        "client_request_id": MCPSendTools.requestIdentifier,
      ], required: ["addresses", "text"]),
    annotations: .send,
    grant: .chats,
    reference: "Texts 1 to \(peopleLimit) people, starting a chat if there is none with exactly "
      + "them, and answers its `chat_id`. Uses the service of the chat they share, or checks once "
      + "whether new people have iMessage. Needs the send grant too, and a token with no list of "
      + "chats. A group needs the Private API or the group chat Shortcut",
    isAvailable: { $0.caller.grants.contains(.send) },
    run: { arguments, context in
      let outcome = try await context.sending.start(
        MCPSendGate.Start(
          tool: "start_chat", arguments: arguments, makesChat: true,
          content: { try newChat(arguments) },
          send: { chat, target in try await target.startChat(chat) },
          expected: { MCPExpectedSend(text: $0.text, chatRow: nil) },
          chatName: { $0.addresses.joined(separator: ", ") }),
        caller: context.caller)
      return MCPSendTools.result(outcome, chatID: outcome.message.chatID ?? "")
    }
  ).tool

  private static func newChat(_ arguments: MCPArguments) throws -> MCPNewChat {
    let given = try arguments.strings("addresses", count: 1...peopleLimit, length: addressLimit)
    var addresses: [String] = []
    for raw in given {
      let address = try fullAddress(raw)
      if !addresses.contains(address) { addresses.append(address) }
    }
    let service = try arguments.string("service", length: 1...16)
    guard service.map(["iMessage", "SMS"].contains) ?? true else {
      throw MCPToolFailure("`service` must be iMessage or SMS.")
    }
    return MCPNewChat(
      addresses: addresses, service: service, text: try MCPSendTools.messageText(arguments))
  }

  /// `raw` as Messages writes an address, or a refusal saying what is missing.
  static func fullAddress(_ raw: String) throws -> String {
    if raw.contains("@") {
      let address = raw.lowercased()
      guard address.wholeMatch(of: /[^\s@;,<>]+@[^\s@;,<>]+\.[^\s@;,<>]+/) != nil else {
        throw MCPToolFailure("That is not an email address.")
      }
      return address
    }
    let number = raw.filter { !" ()-.\u{00A0}".contains($0) }
    guard number.wholeMatch(of: /\+[1-9][0-9]{6,14}/) != nil else {
      throw MCPToolFailure(
        "A phone number needs its country code and a plus sign, such as +12025550143. If you do "
          + "not know the country, ask the person.")
    }
    return number
  }

  // MARK: - Groups

  package static let addPerson = tool(
    Change(
      name: "add_person_to_group",
      title: "Add Person to Group",
      description: "Adds someone to a group chat, as the person whose Mac this is. Everyone in "
        + "the group sees it, and the new person sees what is sent from then on. iMessage groups "
        + "only.",
      arguments: ["address": MCPSchema.string("Who to add. " + address)],
      annotations: .send,
      reference: "Adds an address to a group chat, once Messages confirms it",
      read: { call, chat in
        let address = try person(call.arguments, inGroup: chat)
        guard !contains(address, chat) else {
          throw MCPToolFailure("That person is already in this group.")
        }
        return .added(address)
      }))

  package static let removePerson = tool(
    Change(
      name: "remove_person_from_group",
      title: "Remove Person from Group",
      description: "Removes someone from a group chat, as the person whose Mac this is. Everyone "
        + "in the group sees it. iMessage groups only.",
      arguments: [
        "address": MCPSchema.string("Who to remove: the address list_chats gives for them.")
      ],
      annotations: .removal,
      reference: "Removes an address from a group chat, once Messages confirms it",
      read: { call, chat in
        let address = try person(call.arguments, inGroup: chat)
        guard contains(address, chat) else {
          throw MCPToolFailure("That person is not in this group.")
        }
        return .removed(address)
      }))

  package static let renameGroup = tool(
    Change(
      name: "rename_group",
      title: "Rename Group",
      description: "Changes a group chat's name, for everyone in it. iMessage groups only.",
      arguments: ["name": MCPSchema.string("The new name.", length: nameLimit)],
      annotations: .change,
      reference: "Changes a group chat's name for everyone in it, once Messages confirms it",
      read: { call, chat in
        try requireGroup(chat)
        let raw = try call.arguments.requiredString("name", length: nameLimit)
        let name = MCPTextSanitizer.clean(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
          throw MCPToolFailure("`name` has no characters a reader could see.")
        }
        return .renamed(name)
      }))

  private static func person(
    _ arguments: MCPArguments, inGroup chat: MCPChatReference
  ) throws -> String {
    try requireGroup(chat)
    return try fullAddress(try arguments.requiredString("address", length: addressLimit))
  }

  private static func requireGroup(_ chat: MCPChatReference) throws {
    guard chat.isGroup else {
      throw MCPToolFailure("That chat is with one person. Only a group chat can be changed.")
    }
  }

  private static func contains(_ address: String, _ chat: MCPChatReference) -> Bool {
    chat.participants.contains { $0.lowercased() == address }
  }

  // MARK: - How a chat is shown

  package static let markChatRead = tool(
    Change(
      name: "mark_chat_read",
      title: "Mark Chat Read",
      description: "Marks a chat read, or unread. Marking it read tells the other person their "
        + "message was read, if read receipts are on for that chat.",
      arguments: [
        "read": MCPSchema.boolean("True marks it read, false marks it unread.", default: true)
      ],
      isRequired: false, annotations: .arrange,
      reference: "Marks a chat read or unread. Not held to the rate limit, and raises no alert",
      isMetered: false, isAnnounced: false,
      read: { call, _ in .read(try call.arguments.boolean("read", default: true)) }))

  package static let pinChat = tool(
    Change(
      name: "pin_chat",
      title: "Pin Chat",
      description: "Pins a chat to the top of the person's list in Messages, or unpins it. Nobody "
        + "else sees this.",
      arguments: ["pinned": MCPSchema.boolean("True pins it, false unpins it.", default: true)],
      isRequired: false, annotations: .arrange, feature: .chatPinning,
      reference: "Pins or unpins a chat. Not held to the rate limit, and raises no alert",
      isMetered: false, isAnnounced: false,
      read: { call, _ in .pinned(try call.arguments.boolean("pinned", default: true)) }))

  package static let muteChat = tool(
    Change(
      name: "mute_chat",
      title: "Mute Chat",
      description: "Stops notifications from a chat, until a time or until it is unmuted, or "
        + "turns them back on. Nobody else sees this.",
      arguments: [
        "muted": MCPSchema.boolean("True mutes it, false unmutes it.", default: true),
        "until": .object([
          "type": .string("string"), "format": .string("date-time"),
          "description": .string(
            "When to turn notifications back on: an ISO 8601 date and time with its UTC offset "
              + "or Z. Leave it out to mute until unmuted."),
        ]),
      ],
      isRequired: false, annotations: .arrange, feature: .chatControls,
      reference: "Mutes a chat, until a time when one is given, or unmutes it. Not held to the "
        + "rate limit",
      isMetered: false,
      read: { call, _ in
        let raw = try call.arguments.string("until", length: 1...64)
        guard try call.arguments.boolean("muted", default: true) else {
          guard raw == nil else {
            throw MCPToolFailure("`until` is only for muting. Leave it out to unmute.")
          }
          return .unmuted
        }
        guard let raw else { return .muted(until: nil) }
        let now = call.now
        guard let until = MCPSendTools.instant(raw), until > now else {
          throw MCPToolFailure(
            "`until` must be a time ahead, as an ISO 8601 date and time with its UTC offset or "
              + "Z. It is now \(ISO8601Timestamp.string(from: now)).")
        }
        return .muted(until: until)
      }))

  // MARK: - create_facetime_link

  package static let createFaceTimeLink = MCPGovernedTool(
    name: "create_facetime_link",
    title: "Create FaceTime Link",
    description: "Makes a FaceTime link that anyone who has it can ask to join. It calls nobody: "
      + "send the link in a message to share it.",
    inputSchema: MCPSchema.object([:]),
    outputSchema: MCPSchema.object(
      ["link": MCPSchema.string("The link to share.")], required: ["link"]),
    annotations: .send,
    grant: .chats,
    feature: .faceTime,
    reference: "Makes a FaceTime link and calls nobody. Needs the FaceTime Private API",
    isAvailable: { await $0.sending.target.faceTimeLinksAvailable() },
    run: { arguments, context in
      let outcome = try await context.sending.start(
        MCPSendGate.Start(
          tool: "create_facetime_link", arguments: arguments, makesChat: false, content: {},
          send: { _, target in
            MCPSentMessage(id: nil, sentAt: nil, link: try await target.makeFaceTimeLink())
          }),
        caller: context.caller)
      return MCPToolOutput(
        structured: .object(["link": .string(outcome.message.link ?? "")]), resultCount: 1)
    }
  ).tool

  // MARK: - Shared

  private static let chatID = MCPSchema.string("The chat, from list_chats.")

  private static let output = MCPSchema.object(
    [
      "chat_id": MCPSchema.string("The chat that was changed."),
      "changed": MCPSchema.boolean("Always true: anything else is an error."),
    ], required: ["chat_id", "changed"])

  /// One change to an existing chat, as a tool offers it: what it is called, and the
  /// arguments it takes beside the chat.
  private struct Change: Sendable {
    let name: String
    let title: String
    let description: String
    let arguments: [String: JSONValue]
    var isRequired = true
    let annotations: MCPTool.Annotations
    var feature: PaidFeature?
    let reference: String
    var isMetered = true
    var isAnnounced = true
    let read: @Sendable (MCPSendCall, MCPChatReference) throws -> MCPChatChange
  }

  private static func tool(_ change: Change) -> MCPTool {
    MCPSendingTool(
      name: change.name, title: change.title, description: change.description,
      inputSchema: MCPSchema.object(
        change.arguments.merging(["chat_id": chatID], uniquingKeysWith: { first, _ in first }),
        required: ["chat_id"] + (change.isRequired ? change.arguments.keys.sorted() : [])),
      outputSchema: output, annotations: change.annotations, grant: .chats,
      feature: change.feature, reference: change.reference + ". Needs the Private API",
      isMetered: change.isMetered, isAnnounced: change.isAnnounced,
      isAvailable: MCPSendTools.hasPrivateAPI,
      content: { call, chat in
        let wanted = try change.read(call, chat)
        try await MCPSendTools.requirePrivateAPI(call.target)
        return wanted
      },
      send: { call, wanted in
        try await call.target.change(wanted, inChat: call.chatID)
        return MCPSentMessage(id: nil, sentAt: nil)
      },
      result: { _, chatID in
        MCPToolOutput(
          structured: .object(["chat_id": .string(chatID), "changed": .bool(true)]),
          resultCount: 1)
      }
    ).tool
  }
}
