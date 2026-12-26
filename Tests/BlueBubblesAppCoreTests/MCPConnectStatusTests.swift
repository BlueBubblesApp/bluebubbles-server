//  MCPConnectStatusTests
//  Whether the connect panel says "Waiting" or "Connected", and which refusal it shows while
//  it waits, in what words.
//
//  The relevance rule is the part that can mislead: the endpoint reports every refusal, and a
//  panel that showed another assistant's, or one from before this token existed, would send
//  a person to fix something that is not broken.

import BBAuth
import Foundation
import Testing

@testable import BlueBubblesAppCore

@Suite("The connect panel's status and refusals")
struct MCPConnectStatusTests {

  private static let minted = Date(timeIntervalSince1970: 1_800_000_000)
  private static let id: Int64 = 7

  private static func record(lastUsedAt: Date? = nil) -> MCPClientRecord {
    MCPClientRecord(
      id: id, name: "Claude Code", tokenHint: "abcdefgh", grants: [.read], allowedChats: nil,
      createdAt: minted, expiresAt: nil, lastUsedAt: lastUsedAt)
  }

  private static func refusal(
    _ reason: MCPRefusal.Reason, clientID: Int64? = nil, after seconds: TimeInterval = 5
  ) -> MCPRefusal {
    MCPRefusal(reason: reason, clientID: clientID, at: minted.addingTimeInterval(seconds))
  }

  // MARK: - Status

  @Test("Waiting until the token's row records a use, then connected")
  func status() {
    #expect(MCPConnectStatus(client: nil) == .waiting, "a row not read yet is waiting")
    #expect(MCPConnectStatus(client: Self.record()) == .waiting)
    #expect(MCPConnectStatus(client: Self.record(lastUsedAt: Self.minted)) == .connected)
  }

  @Test("Waiting names the assistant and is no color; connected is good")
  func statusWords() {
    #expect(MCPConnectStatus.waiting.sentence(for: .cursor) == "Waiting for Cursor to connect…")
    #expect(MCPConnectStatus.connected.sentence(for: .cursor).hasPrefix("Connected"))
    #expect(MCPConnectStatus.waiting.tone == .informational)
    #expect(MCPConnectStatus.connected.tone == .good)
  }

  // MARK: - Which refusal is shown

  private static func shown(
    _ refusal: MCPRefusal?, status: MCPConnectStatus = .waiting
  ) -> MCPRefusal? {
    MCPRefusalHint.relevant(
      refusal, clientID: id, mintedAt: minted, status: status, isStdioBridgeAllowed: false)
  }

  @Test("A refusal naming this token is shown; one naming another token is not")
  func namedToken() {
    let mine = Self.refusal(.tokenRevoked, clientID: Self.id)
    #expect(Self.shown(mine) == mine)
    #expect(Self.shown(Self.refusal(.tokenRevoked, clientID: 8)) == nil)
  }

  @Test("A refusal before a token is read is shown; one that needs a token and names none is not")
  func unnamedToken() {
    for reason in MCPRefusal.Reason.allCases {
      let unnamed = Self.refusal(reason)
      #expect(
        (Self.shown(unnamed) != nil) == MCPRefusalHint.precedesToken(reason), "\(reason)")
    }
    #expect(MCPRefusalHint.precedesToken(.blocked))
    #expect(MCPRefusalHint.precedesToken(.notReachable))
    #expect(MCPRefusalHint.precedesToken(.fromWebPage))
    #expect(MCPRefusalHint.precedesToken(.tokenMissing))
    #expect(MCPRefusalHint.precedesToken(.tokenUnknown))
    #expect(MCPRefusalHint.precedesToken(.stdioBridgeOff))
    #expect(!MCPRefusalHint.precedesToken(.tokenExpired))
    #expect(!MCPRefusalHint.precedesToken(.tokenRevoked))
  }

  @Test("A bridge refusal is not shown once Allow Claude Desktop is on: it has been answered")
  func bridgeRefusalAnswered() {
    let refused = Self.refusal(.stdioBridgeOff)
    #expect(Self.shown(refused) == refused)
    #expect(
      MCPRefusalHint.relevant(
        refused, clientID: Self.id, mintedAt: Self.minted, status: .waiting,
        isStdioBridgeAllowed: true) == nil)
    let other = Self.refusal(.tokenUnknown)
    #expect(
      MCPRefusalHint.relevant(
        other, clientID: Self.id, mintedAt: Self.minted, status: .waiting,
        isStdioBridgeAllowed: true) == other, "only the bridge's refusal is answered by it")
  }

  @Test("A refusal from before the token was minted is not shown; one at that moment is")
  func onlyAfterMinting() {
    #expect(Self.shown(Self.refusal(.tokenUnknown, after: -1)) == nil)
    #expect(Self.shown(Self.refusal(.tokenUnknown, after: 0)) != nil)
  }

  @Test("Once the token has been used no refusal is shown")
  func hiddenOnceConnected() {
    #expect(Self.shown(Self.refusal(.tokenUnknown), status: .connected) == nil)
    #expect(Self.shown(Self.refusal(.tokenRevoked, clientID: Self.id), status: .connected) == nil)
    #expect(Self.shown(nil) == nil)
  }

  // MARK: - What it says

  @Test("Every reason says what to do", arguments: MCPRefusal.Reason.allCases)
  func everyReasonHasASentence(_ reason: MCPRefusal.Reason) {
    for assistant in MCPAssistant.allCases {
      let sentence = MCPRefusalHint.sentence(for: reason, assistant: assistant)
      #expect(!sentence.isEmpty)
      #expect(sentence.hasSuffix("."), "\(reason) for \(assistant.title)")
    }
  }

  @Test("Each reason names its own fix")
  func wording() {
    func says(_ reason: MCPRefusal.Reason, _ assistant: MCPAssistant = .claudeCode) -> String {
      MCPRefusalHint.sentence(for: reason, assistant: assistant)
    }
    #expect(says(.blocked).contains("Settings \u{203A} Security"))
    #expect(says(.notReachable).contains("Reachable From"))
    #expect(says(.notReachable).contains("Agent & MCP page"))
    #expect(says(.fromWebPage).contains("MCP clients are not web pages"))
    #expect(says(.tokenMissing).contains("Copy the configuration again"))
    #expect(says(.tokenMissing, .codex).contains("BLUEBUBBLES_MCP_TOKEN"))
    #expect(says(.tokenMissing, .codex).contains("new terminal window"))
    #expect(says(.tokenUnknown).contains("different token"))
    #expect(says(.tokenUnknown).contains("copy the configuration again"))
    #expect(says(.tokenExpired).contains("expired"))
    #expect(says(.tokenExpired).contains("Create a new token"))
    #expect(says(.tokenRevoked).contains("revoked"))
    #expect(says(.tokenRevoked).contains("Create a new token"))
    #expect(says(.stdioBridgeOff, .claudeDesktop).contains("Turn on the switch above"))
    #expect(says(.stdioBridgeOff, .cursor).contains("Agent & MCP page"))
    #expect(!says(.stdioBridgeOff, .cursor).contains("above"))
  }

  @Test("A refusal is drawn as something waiting on a person")
  func refusalTone() {
    #expect(MCPRefusalHint.tone == .attention)
  }
}
