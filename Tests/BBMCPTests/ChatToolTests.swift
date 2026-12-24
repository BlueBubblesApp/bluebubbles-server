//  ChatToolTests
//  Starting a chat, managing the ones there are, and making a FaceTime link: who may, what an
//  address has to look like, and which rules of `MCPSendGate` each one meets.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import Foundation
import Testing

@testable import BBMCP

@Suite("MCP chat tools")
struct ChatToolTests {

  private static let manager = MCPHarness.caller([.read, .send, .chats])
  private static let member = "someone@example.com"
  private static let number = "+12025550143"

  /// Chat A is a group holding `member`; chat B is with one person.
  private static func harness(
    _ settings: SendSettings = SendSettings(),
    change: (inout ScriptedSendTarget.Script) -> Void = { _ in }
  ) -> MCPHarness {
    var script = ScriptedSendTarget.Script(chats: [MCPHarness.chatA: 1, MCPHarness.chatB: 2])
    script.groups = [1: [member, "other@example.com"]]
    change(&script)
    return MCPHarness(sending: settings, target: script)
  }

  private static func call(
    _ harness: MCPHarness, _ tool: String, _ arguments: [String: JSONValue],
    chat: String = MCPHarness.chatA, caller: MCPCaller = ChatToolTests.manager
  ) async -> MCPReply {
    let base: [String: JSONValue] = ["chat_id": .string(chat)]
    return await harness.call(tool, base.merging(arguments) { $1 }, caller: caller)
  }

  private static func start(
    _ harness: MCPHarness, _ addresses: [String], more: [String: JSONValue] = [:],
    caller: MCPCaller = ChatToolTests.manager
  ) async -> MCPReply {
    let base: [String: JSONValue] = [
      "addresses": .array(addresses.map(JSONValue.string)), "text": .string("BB test"),
    ]
    return await harness.call("start_chat", base.merging(more) { $1 }, caller: caller)
  }

  // MARK: - The grant

  @Test("Every tool that takes an address is under the chats grant, and none is under send")
  func addressesNeedTheGrant() {
    let taking = MCPToolRegistry.standard.tools.filter {
      let names = Set($0.inputSchema["properties"]?.objectKeys ?? [])
      return $0.grant.changesMessages && !names.isDisjoint(with: ["address", "addresses"])
    }
    #expect(
      Set(taking.map(\.name))
        == ["start_chat", "add_person_to_group", "remove_person_from_group"])
    #expect(taking.allSatisfy { $0.grant == .chats })
  }

  @Test("A token that may only send is refused all of them, and is not shown them")
  func sendGrantIsNotEnough() async {
    let harness = Self.harness()
    let sender = MCPHarness.caller([.read, .send])
    #expect(await Self.start(harness, [Self.number], caller: sender).isToolError)
    #expect(await Self.call(harness, "pin_chat", [:], caller: sender).isToolError)
    #expect(harness.target.script.value.started.isEmpty)
    #expect(harness.target.script.value.changes.isEmpty)
    #expect(harness.sending.value.refusals.map(\.reason) == [.grantMissing, .grantMissing])

    let names =
      await harness.legacy("tools/list", caller: sender)
      .result?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
    let managing = MCPToolRegistry.standard.tools.filter { $0.grant == .chats }.map(\.name)
    #expect(managing.count == 8)
    #expect(Set(managing).isDisjoint(with: names))
  }

  @Test("Starting a chat needs the send grant too, and Allow Sending stops everything")
  func startNeedsBoth() async {
    let harness = Self.harness()
    let quiet = MCPHarness.caller([.read, .chats])
    #expect(await Self.start(harness, [Self.number], caller: quiet).isToolError)
    #expect(harness.target.script.value.started.isEmpty)

    let off = Self.harness(SendSettings(allowSending: false))
    #expect(await Self.start(off, [Self.number]).isToolError)
    #expect(await Self.call(off, "pin_chat", [:]).isToolError)
    #expect(await off.call("create_facetime_link", [:], caller: Self.manager).isToolError)
    #expect(off.sending.value.refusals.allSatisfy { $0.reason == .sendingDisabled })
    #expect(off.target.script.value.changes.isEmpty)
  }

  // MARK: - start_chat

  @Test("A chat is started with full addresses, answered with its id and announced")
  func starts() async {
    let harness = Self.harness()
    let reply = await Self.start(harness, ["+1 (202) 555-0143", "Someone@Example.com"])
    #expect(!reply.isToolError)
    #expect(reply.structured?["chat_id"] == .string("any;-;new"))
    #expect(
      harness.target.script.value.started == [
        MCPNewChat(addresses: [Self.number, Self.member], service: nil, text: "BB test")
      ])
    #expect(harness.sending.value.notices.map(\.chatName) == ["Chat 99"])
  }

  @Test("A service is passed on only when the call named one, and must be one there is")
  func namedService() async {
    let harness = Self.harness()
    _ = await Self.start(harness, [Self.number], more: ["service": .string("SMS")])
    #expect(harness.target.script.value.started.map(\.service) == ["SMS"])
    harness.clock.advance(by: 5)
    #expect(await Self.start(harness, [Self.number], more: ["service": .string("fax")]).isToolError)
    #expect(harness.target.script.value.started.count == 1)
  }

  @Test(
    "An address that is not a full one is refused, never completed",
    arguments: [
      "2025550143", "555-0143", "someone@example", "a b@example.com",
      "iMessage;-;+12025550143", "Mom",
    ])
  func incompleteAddresses(address: String) async {
    let harness = Self.harness()
    #expect(await Self.start(harness, [address]).isToolError)
    #expect(harness.target.script.value.started.isEmpty)
    #expect(harness.sending.value.refusals.map(\.reason) == [.contentRefused])
  }

  @Test("A token kept to some chats cannot start another")
  func confined() async {
    var settings = SendSettings()
    settings.allowlists["client-1"] = [MCPHarness.chatA]
    let harness = Self.harness(settings)
    #expect(await Self.start(harness, [Self.number]).isToolError)
    #expect(harness.sending.value.refusals.map(\.reason) == [.chatNotAllowed])
    // It may still manage the group it was given.
    #expect(
      !(await Self.call(harness, "add_person_to_group", ["address": .string(Self.number)]))
        .isToolError)
    #expect(harness.target.script.value.changes == [.added(Self.number)])
  }

  @Test("From beyond the local network, nothing works without a list of chats")
  func remote() async {
    let harness = Self.harness()
    let remote = MCPHarness.caller([.read, .send, .chats], isRemote: true)
    #expect(await Self.start(harness, [Self.number], caller: remote).isToolError)
    #expect(await harness.call("create_facetime_link", [:], caller: remote).isToolError)
    #expect(
      harness.sending.value.refusals.map(\.reason) == [.allowlistRequired, .allowlistRequired])
    #expect(harness.target.script.value.links == 0)
  }

  @Test("A retry with the same identifier starts one chat")
  func retry() async {
    let harness = Self.harness()
    let id: [String: JSONValue] = ["client_request_id": .string("retry-1")]
    _ = await Self.start(harness, [Self.number], more: id)
    let again = await Self.start(harness, [Self.number], more: id)
    #expect(again.structured?["duplicate"] == .bool(true))
    #expect(again.structured?["chat_id"] == .string("any;-;new"))
    #expect(harness.target.script.value.started.count == 1)
  }

  // MARK: - Groups

  @Test("A group is renamed, and people are added and removed")
  func groups() async {
    let harness = Self.harness()
    for (tool, arguments) in [
      ("rename_group", ["name": JSONValue.string(" Trip ")]),
      ("add_person_to_group", ["address": .string(Self.number)]),
      ("remove_person_from_group", ["address": .string("Someone@example.com")]),
    ] {
      #expect(!(await Self.call(harness, tool, arguments)).isToolError, "\(tool)")
      harness.clock.advance(by: 5)
    }
    #expect(
      harness.target.script.value.changes
        == [.renamed("Trip"), .added(Self.number), .removed(Self.member)])
    #expect(harness.sending.value.notices.count == 3)
  }

  @Test("A chat with one person, somebody already there and somebody not there are refused")
  func groupRefusals() async {
    let harness = Self.harness()
    let refused = [
      await Self.call(
        harness, "rename_group", ["name": .string("Trip")], chat: MCPHarness.chatB),
      await Self.call(harness, "add_person_to_group", ["address": .string(Self.member)]),
      await Self.call(harness, "remove_person_from_group", ["address": .string(Self.number)]),
      await Self.call(harness, "rename_group", ["name": .string("  ")]),
    ]
    for reply in refused { #expect(reply.isToolError) }
    #expect(harness.target.script.value.changes.isEmpty)
  }

  // MARK: - How a chat is shown

  @Test("Reading, pinning and muting are not held to the limit; only muting is announced")
  func arranging() async {
    let harness = Self.harness()
    let until = "2100-01-01T09:00:00Z"
    let calls: [(String, [String: JSONValue])] = [
      ("mark_chat_read", [:]), ("mark_chat_read", ["read": .bool(false)]), ("pin_chat", [:]),
      ("pin_chat", ["pinned": .bool(false)]), ("mute_chat", [:]),
      ("mute_chat", ["until": .string(until)]), ("mute_chat", ["muted": .bool(false)]),
    ]
    for (tool, arguments) in calls {
      #expect(!(await Self.call(harness, tool, arguments)).isToolError, "\(tool)")
    }
    #expect(
      harness.target.script.value.changes == [
        .read(true), .read(false), .pinned(true), .pinned(false), .muted(until: nil),
        .muted(until: Date(timeIntervalSince1970: 4_102_477_200)), .unmuted,
      ])
    #expect(harness.sending.value.notices.map(\.tool) == ["mute_chat", "mute_chat", "mute_chat"])
    let past = await Self.call(harness, "mute_chat", ["until": .string("2001-01-01T00:00:00Z")])
    #expect(past.isToolError)
  }

  @Test("Managing a chat needs the Private API")
  func needsThePrivateAPI() async {
    let harness = Self.harness { $0.privateAPIConnected = false }
    #expect(await Self.call(harness, "pin_chat", [:]).isToolError)
    #expect(harness.target.script.value.changes.isEmpty)
    #expect(!(await Self.start(harness, [Self.number])).isToolError)
  }

  // MARK: - FaceTime

  @Test("A FaceTime link is handed back, counted and announced with no chat")
  func faceTimeLink() async {
    let harness = Self.harness()
    let reply = await harness.call("create_facetime_link", [:], caller: Self.manager)
    #expect(reply.structured?["link"] == .string("https://facetime.example.com/join"))
    #expect(harness.sending.value.notices.map(\.chatName) == [nil])
    #expect(await harness.call("create_facetime_link", [:], caller: Self.manager).isToolError)
    #expect(harness.sending.value.refusals.map(\.reason) == [.rateLimited])
  }
}
