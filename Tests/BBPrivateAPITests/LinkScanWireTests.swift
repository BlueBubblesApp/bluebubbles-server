//  LinkScanWireTests
//  `ddScan` on the helper wire: present on both send actions, as a boolean, whichever way it
//  goes. Multipart is the action most easily sent without it, and a helper that read it as
//  absent would send every multipart message unscanned.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBPrivateAPI
import BBPrivateAPIContract
import Foundation
import Testing

/// Records each payload and answers with a message GUID.
private actor RecordingTransport: PrivateAPITransport {
  var connectedProcesses: Set<HelperHost> { [.messages] }

  private(set) var payloads: [WireJSON] = []

  func start() async throws {}
  func stop() async {}

  @discardableResult
  func request(
    action: String, data: WireJSON, timeout: Duration, to host: HelperHost
  ) async throws -> WireJSON? {
    payloads.append(data)
    return SentMessage(
      guid: MessageGUID("00000000-0000-0000-0000-000000000001"),
      chat: ChatIdentifier("chat000000000000000001"), sentAt: Date(wireMilliseconds: 0)
    ).wire.json
  }

  nonisolated var events: AsyncStream<PrivateAPIEvent> { AsyncStream { $0.finish() } }
  var lastPayload: WireJSON? { payloads.last }
}

@Suite("ddScan over the wire")
struct LinkScanWireTests {

  private let chat = ChatIdentifier("iMessage;-;+15551234567")

  @Test("A text send carries ddScan", arguments: [true, false])
  func text(_ scan: Bool) async throws {
    let transport = RecordingTransport()
    let client = PrivateAPIClient(transport: transport)
    _ = try await client.sendMessage(
      SendMessageRequest(chat: chat, text: "BB test", scanForLinks: scan))
    #expect(await transport.lastPayload?["ddScan"] == .bool(scan))
  }

  @Test("A multipart send carries ddScan", arguments: [true, false])
  func multipart(_ scan: Bool) async throws {
    let transport = RecordingTransport()
    let client = PrivateAPIClient(transport: transport)
    _ = try await client.sendMultipart(
      SendMultipartRequest(
        chat: chat, parts: [MessagePart(text: "BB test")], scanForLinks: scan))
    #expect(await transport.lastPayload?["ddScan"] == .bool(scan))
  }
}
