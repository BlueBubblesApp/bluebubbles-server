//  ToolsModelTests
//  A program panel's buttons, run on tasks the model owns.
//
//  A `Task {}` per button is one nothing can wait for or stop: an install finishing after the
//  server stopped writes a status into a model that has just cleared them. These pin the
//  model's tasks instead: a press is one action per program, busy from the
//  press rather than from the manager's first report, a refusal is said, and a stop waits for
//  what is running before it clears.

import BBBuiltIns
import BBServiceKit
import BBTestCore
import BBTestSupport
import BBTooling
import BlueBubblesAppCore
import Foundation
import Testing

@Suite("Tools model")
@MainActor
struct ToolsModelTests {

  private static func manager() async -> ToolManager {
    let manager = ToolManager(
      store: ToolStore(
        root: FileManager.default.temporaryDirectory
          .appendingPathComponent("bb-tools-model-\(UUID().uuidString)", isDirectory: true)),
      transport: FakeHTTPTransport.unreachable(),
      discovery: ToolDiscovery(prefixes: []))
    await manager.register(BuiltInTools.zrok)
    return manager
  }

  @Test("A press is busy at once, runs to the end, and a refusal is said")
  func pressRunsOnTheModel() async throws {
    let alerts = RecordingAlerts()
    let tools = ToolsModel()
    tools.attach(await Self.manager(), alerts: alerts)
    try await waitUntil("the first status") { tools.status(.zrok) != nil }

    // Nothing is installed, so there is nothing to go back to.
    tools.start(.revert, for: .zrok)
    #expect(tools.isActing(on: .zrok))
    // A second press while the first runs is the same button pressed twice.
    tools.start(.revert, for: .zrok)
    await tools.settle(.zrok)

    #expect(!tools.isActing(on: .zrok))
    #expect(await alerts.titles == ["Could not go back to the previous version"])
  }

  @Test("With no server a press does nothing and holds nothing")
  func noServer() {
    let tools = ToolsModel()
    tools.start(.checkAgain, for: .zrok)
    #expect(!tools.isActing(on: .zrok))
  }

  @Test("A stop waits for the action running and clears what it held")
  func detachStopsActions() async throws {
    let tools = ToolsModel()
    tools.attach(await Self.manager(), alerts: RecordingAlerts())
    try await waitUntil("the first status") { tools.status(.zrok) != nil }

    tools.start(.checkAgain, for: .zrok)
    await tools.detach()

    #expect(!tools.isActing(on: .zrok))
    #expect(tools.statuses.isEmpty)
    #expect(tools.unidentifiedChoice(for: .zrok) == nil)
  }
}
