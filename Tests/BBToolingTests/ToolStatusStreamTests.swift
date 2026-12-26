//  ToolStatusStreamTests
//  A follower of the tool manager hears the newest status of every tool that moved, and never
//  a backlog of one tool's.
//
//  Each status is one tool's, so keeping only the newest element would lose the others, and
//  keeping all of them lets a follower that stopped reading hold every progress tick of every
//  download. Merging by tool id is the one policy that loses nothing a reader needs.

import BBCore
import Foundation
import Testing

@testable import BBTooling

@Suite("Tool status stream")
struct ToolStatusStreamTests {

  private func manager(with ids: [String]) async throws -> ToolManager {
    let manager = ToolManager(
      store: ToolStore(root: try ToolFixtures.temporaryDirectory()),
      transport: StubToolTransport())
    for id in ids {
      await manager.register(ToolFixtures.unsignedDescriptor(id: id, executableName: id))
    }
    return manager
  }

  @Test("A follower that read late hears every tool that moved, once each")
  func lateFollowerHearsEveryTool() async throws {
    let manager = try await manager(with: ["first", "second"])
    var follower = await manager.stream().makeAsyncIterator()

    try await manager.setPreference(.dedicated, for: "first")
    try await manager.setPreference(.dedicated, for: "second")
    try await manager.setPreference(.automatic, for: "first")

    let moved = try #require(await follower.next())
    #expect(Set(moved.keys) == ["first", "second"])
    #expect(moved["first"]?.preference == .automatic, "the newest status of a tool wins")
    #expect(moved["second"]?.preference == .dedicated)
  }

  @Test("A follower that keeps up hears each change as it happens")
  func currentFollowerHearsEach() async throws {
    let manager = try await manager(with: ["first"])
    var follower = await manager.stream().makeAsyncIterator()

    try await manager.setPreference(.dedicated, for: "first")
    #expect(await follower.next()?["first"]?.preference == .dedicated)
    try await manager.setPreference(.automatic, for: "first")
    #expect(await follower.next()?["first"]?.preference == .automatic)
  }
}
