//  ConformanceHarnessTests
//  The endpoint on a real loopback listener, for the protocol's own conformance suite.
//
//  The unit suites assert this server's reading of the specification. The specification's
//  conformance framework (`@modelcontextprotocol/conformance`) asserts the specification's,
//  and it speaks HTTP, so this harness mounts `MCPEndpoint.handle` on a loopback port inside
//  the test process, over a scripted data source and a stub authenticator: every request is
//  the same caller, holding the read and contacts grants. Nothing here is in a shipping
//  binary, no credential exists to leak, and no real message is read.
//
//  Two tests:
//
//  - The first always runs. It drives both eras over real HTTP, so the harness itself is
//    known to work and the header rules are exercised through a real HTTP stack rather than
//    a dictionary.
//  - The second runs the conformance suite, and only when asked, because the suite is an
//    npm package: running it downloads and executes code, which is the owner's decision on
//    each machine, and `swift test` otherwise needs no network. It needs `npx` on the PATH:
//
//        BB_MCP_CONFORMANCE=1 swift test --filter ConformanceHarnessTests
//
//    That runs the release pinned in `ConformanceSuite`, once per protocol era, against a
//    baseline of the failures this server expects. A failure off the baseline fails the
//    test, and so does a baseline entry that has started passing. Set
//    `BB_MCP_CONFORMANCE_OUTPUT` to a directory to keep each check's JSON and the suite's
//    log; without it they go to a temporary directory that is removed.
//
//  The suite's scenarios call tools by fixed names, so the harness's registry is the
//  shipping one plus `ConformanceFixtureTools`.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBHTTPAPI
import BBHTTPServer
import BBMCP
import BBTestHTTP
import Foundation
import HTTPTypes
import Hummingbird
import Testing

@Suite("MCP conformance harness")
struct ConformanceHarnessTests {

  static let path = "/mcp"

  /// Serves a scripted endpoint on a loopback port for the length of `body`.
  static func serving<Result>(_ body: (Int) async throws -> Result) async throws -> Result {
    var script = ScriptedDataSource.Script()
    script.chats = [
      MCPChat(
        id: MCPHarness.chatA, displayName: nil,
        participants: [MCPParticipant(address: "someone@example.com", name: "Sam Example")],
        isGroup: false, service: "iMessage",
        lastMessageAt: Date(timeIntervalSince1970: 1_717_243_200), lastMessageText: "message 0")
    ]
    script.messages[MCPHarness.chatA] = MCPHarness.messages(12, in: MCPHarness.chatA)
    script.contacts = [MCPContact(name: "Sam Example", addresses: ["someone@example.com"])]
    let endpoint = MCPEndpoint(
      data: ScriptedDataSource(script),
      registry: MCPToolRegistry(
        tools: MCPToolRegistry.standard.tools + ConformanceFixtureTools.all))

    let router = Router(context: BBRequestContext.self)
    for method in [HTTPRequest.Method.post, .get, .delete] {
      router.on(RouterPath(path), method: method) { request, _ in
        let buffer = try await request.body.collect(upTo: 256 * 1024)
        var headers: [String: String] = [:]
        for field in request.headers { headers[field.name.rawName] = field.value }
        let answer = await endpoint.handle(
          MCPHTTPRequest(
            method: request.method.rawValue, headers: headers,
            body: Data(buffer.readableBytesView)),
          caller: MCPHarness.caller())
        var fields = HTTPFields()
        for (name, value) in answer.headers {
          if let name = HTTPField.Name(name) { fields[name] = value }
        }
        return Response(
          status: .init(code: answer.status), headers: fields,
          body: .init(byteBuffer: ByteBuffer(bytes: Array(answer.body))))
      }
    }

    let listener = HTTPListener()
    try await listener.start(router: router, host: "127.0.0.1", port: 0)
    let result: Result
    do {
      result = try await body(try await listener.boundPortOrFail())
    } catch {
      await listener.stop()
      throw error
    }
    await listener.stop()
    return result
  }

  @Test("The harness serves both eras over real HTTP")
  func servesBothEras() async throws {
    try await Self.serving { port in
      let accept = ["Accept": "application/json, text/event-stream"]

      let initialize = try await TestHTTPServer.send(
        port: port, method: "POST", path: Self.path, headers: accept,
        body: Data(
          #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#
            .utf8))
      #expect(initialize.status == 200)
      #expect(initialize.body?["result"]?["protocolVersion"] == .string("2025-11-25"))
      #expect(initialize.headers["mcp-session-id"] == nil)
      #expect(initialize.headers["content-type"]?.hasPrefix("application/json") == true)

      let initialized = try await TestHTTPServer.send(
        port: port, method: "POST", path: Self.path, headers: accept,
        body: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
      #expect(initialized.status == 202)
      #expect(initialized.data.isEmpty)

      var modern = accept
      modern["MCP-Protocol-Version"] = "2026-07-28"
      modern["Mcp-Method"] = "tools/call"
      modern["Mcp-Name"] = "get_chat_messages"
      let call = try await TestHTTPServer.send(
        port: port, method: "POST", path: Self.path, headers: modern,
        body: MCPHarness.body(
          .object([
            "jsonrpc": .string("2.0"), "id": .string("call-1"), "method": .string("tools/call"),
            "params": .object([
              "name": .string("get_chat_messages"),
              "arguments": .object(["chat_id": .string(MCPHarness.chatA), "limit": .int(5)]),
              "_meta": .object([
                "io.modelcontextprotocol/protocolVersion": .string("2026-07-28"),
                "io.modelcontextprotocol/clientCapabilities": .object([:]),
              ]),
            ]),
          ])))
      #expect(call.status == 200)
      #expect(call.body?["id"] == .string("call-1"))
      #expect(call.body?["result"]?["resultType"] == .string("complete"))
      #expect(
        call.body?["result"]?["structuredContent"]?["messages"]?.arrayValue?.count == 5)

      // The header rules, through a real HTTP stack: a mismatch is a 400 with the code.
      modern["Mcp-Name"] = "list_chats"
      let mismatch = try await TestHTTPServer.send(
        port: port, method: "POST", path: Self.path, headers: modern,
        body: MCPHarness.body(
          .object([
            "jsonrpc": .string("2.0"), "id": .int(2), "method": .string("tools/call"),
            "params": .object([
              "name": .string("get_chat_messages"),
              "_meta": .object([
                "io.modelcontextprotocol/protocolVersion": .string("2026-07-28"),
                "io.modelcontextprotocol/clientCapabilities": .object([:]),
              ]),
            ]),
          ])))
      #expect(mismatch.status == 400)
      #expect(mismatch.body?["error"]?["code"]?.intValue == -32020)

      let stream = try await TestHTTPServer.send(
        port: port, method: "GET", path: Self.path, headers: accept)
      #expect(stream.status == 405)
      #expect(stream.headers["allow"] == "POST")

      let end = try await TestHTTPServer.send(
        port: port, method: "DELETE", path: Self.path, headers: accept)
      #expect(end.status == 405)
    }
  }

  private static let environment = ProcessInfo.processInfo.environment

  @Test(
    "The protocol's conformance suite passes against the endpoint, but for its baseline",
    .enabled(
      if: environment["BB_MCP_CONFORMANCE"] == "1",
      "set BB_MCP_CONFORMANCE=1 to run the suite; it downloads and runs an npm package"),
    .timeLimit(.minutes(10)), arguments: ConformanceSuite.revisions)
  func conformanceSuite(_ revision: String) async throws {
    let files = FileManager.default
    let kept = Self.environment["BB_MCP_CONFORMANCE_OUTPUT"].map {
      URL(fileURLWithPath: $0, isDirectory: true)
    }
    let directory = (kept ?? files.temporaryDirectory.appendingPathComponent(UUID().uuidString))
      .appendingPathComponent(revision, isDirectory: true)
    try files.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
      // A temporary directory nobody asked to keep. Failing to remove it loses nothing.
      if kept == nil { try? files.removeItem(at: directory.deletingLastPathComponent()) }
    }
    let baseline = directory.appendingPathComponent("expected-failures.yml")
    try Data(ConformanceSuite.baseline(for: revision).utf8).write(to: baseline)
    let log = directory.appendingPathComponent("suite.log")
    _ = files.createFile(atPath: log.path, contents: nil)

    try await Self.serving { port in
      let output = try FileHandle(forWritingTo: log)
      defer { try? output.close() }  // Already written; a failed close changes no verdict.
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
      process.arguments =
        ["npx"]
        + ConformanceSuite.arguments(
          url: "http://127.0.0.1:\(port)\(Self.path)", revision: revision,
          baseline: baseline.path, results: directory.appendingPathComponent("results").path)
      // The suite writes beside itself when it is given nowhere else; keep that out of the tree.
      process.currentDirectoryURL = directory
      process.standardOutput = output
      process.standardError = output
      let status: Int32 = try await withCheckedThrowingContinuation { continuation in
        process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
        do {
          try process.run()
        } catch {
          process.terminationHandler = nil
          continuation.resume(throwing: error)
        }
      }
      let text = String(decoding: try Data(contentsOf: log), as: UTF8.self)
      let summary = text.range(of: "=== SUMMARY ===").map { String(text[$0.lowerBound...]) }
      #expect(
        status == 0,
        """
        \(ConformanceSuite.package)@\(ConformanceSuite.version) exited \(status) for \(revision).
        \(summary ?? text)
        """)
    }
  }
}
