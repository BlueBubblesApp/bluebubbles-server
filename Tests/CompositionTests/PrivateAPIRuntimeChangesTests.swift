//  PrivateAPIRuntimeChangesTests
//  The container announces each runtime it publishes and withdraws, and nothing else.
//
//  The app follows the runtime's state, and the runtime is replaced whenever the Private API
//  service restarts. Without an announcement the app could only notice a replacement by
//  re-reading the container and comparing identity on every health snapshot, which is what
//  it did. These hold the stream to the three cases a follower depends on.

import BBPrivateAPI
import BBPrivateAPIContract
import BBTestSupport
import Foundation
import Testing

@testable import BlueBubblesServerCore

@Suite("Private API runtime changes")
struct PrivateAPIRuntimeChangesTests {

  /// A switched-off runtime opens no socket, which is what lets a test build one.
  private static func runtime() -> PrivateAPIRuntime {
    PrivateAPIRuntime(
      configuration: PrivateAPIConfiguration(
        isEnabled: false,
        socketPath: NSTemporaryDirectory() + "bb-changes-\(UUID().uuidString.prefix(8)).sock"
      )
    )
  }

  @Test("Publishing, replacing and withdrawing a runtime are each announced once")
  func eachRuntimeIsAnnounced() async throws {
    let context = try await AppContextFixture.make()
    var changes = context.privateAPIRuntimeChanges().makeAsyncIterator()
    let first = Self.runtime()
    let second = Self.runtime()
    let helpers: Set<HelperHost> = [HelperHost.messages]

    await context.publish(
      PrivateAPIPublication(client: FailingPrivateAPI(), runtime: first, enabledHelpers: helpers),
      at: .privateAPI)
    let publishedFirst = try #require(await changes.next()) === first
    #expect(publishedFirst)

    // The same runtime again, as a helper switch moving does: not a change. The next element
    // the follower sees is the replacement, not a repeat of the first.
    await context.publish(
      PrivateAPIPublication(client: FailingPrivateAPI(), runtime: first, enabledHelpers: []),
      at: .privateAPI)
    await context.publish(
      PrivateAPIPublication(client: FailingPrivateAPI(), runtime: second, enabledHelpers: helpers),
      at: .privateAPI)
    let publishedSecond = try #require(await changes.next()) === second
    #expect(publishedSecond)

    await context.withdraw(RuntimeKey<PrivateAPIPublication>.privateAPI)
    let withdrawn = try #require(await changes.next())
    #expect(withdrawn == nil)
  }
}
