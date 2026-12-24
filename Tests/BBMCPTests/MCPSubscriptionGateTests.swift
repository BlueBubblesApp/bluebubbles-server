//  MCPSubscriptionGateTests
//  A tool says it needs a plan exactly when the REST route for the same thing does.
//
//  The interface a tool calls refuses it either way (`SubscriptionEnforcementTests`). What a
//  tool declares is what a model is told before it calls, and what is refused before a send is
//  counted. This pairs every tool with the route group that does its job, and fails for a tool
//  with no entry: a new tool has to say.

import BBHTTPAPI
import BBLicenseModel
import BBMCP
import Testing

@Suite("MCP subscription gating")
struct MCPSubscriptionGateTests {

  /// The additive group each tool does the job of. Nil for a tool whose job is on v1, which is
  /// never paid, or is this endpoint's own.
  static let groups: [String: RouteGroup?] = [
    "get_server_status": nil, "list_chats": nil, "get_chat_messages": nil,
    "search_messages": nil, "get_recent_messages": nil, "list_unanswered_chats": nil,
    "get_attachment": nil, "save_attachment": nil,
    "find_contact": nil, "send_message": nil, "send_attachment": nil,
    // The server's own timer, `message/schedule` on v1, and not Messages' Send Later.
    "schedule_message": nil, "list_scheduled_messages": nil, "cancel_scheduled_message": nil,
    "react_to_message": nil, "edit_message": nil, "unsend_message": nil,
    "start_chat": nil, "add_person_to_group": nil, "remove_person_from_group": nil,
    "rename_group": nil, "mark_chat_read": nil,
    "get_poll": AdditiveRoutes.polls, "create_poll": AdditiveRoutes.polls,
    "vote_in_poll": AdditiveRoutes.polls, "add_poll_option": AdditiveRoutes.polls,
    "pin_chat": AdditiveRoutes.chatPinning, "mute_chat": AdditiveRoutes.chatControls,
    "create_facetime_link": AdditiveRoutes.faceTime,
  ]

  @Test("Every tool asks for the plan its route asks for")
  func toolsMatchRoutes() throws {
    let tools = MCPToolRegistry.standard.tools
    #expect(Set(tools.map(\.name)) == Set(Self.groups.keys))
    for tool in tools {
      let group = try #require(Self.groups[tool.name], "\(tool.name) names no route group")
      #expect(tool.feature == group?.feature, "\(tool.name)")
    }
  }
}
