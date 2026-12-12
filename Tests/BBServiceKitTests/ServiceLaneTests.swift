//  ServiceLaneTests
//  The two guarantees that keep a service's lane from being `OneAtATime`: operations run in
//  the order they reached the registry, whatever their callers' priorities, and nothing a
//  caller does to its own task cancels or drops one.
//
//  Each operation is issued only once the one before it is visibly queued (its ticket is the
//  lane's), so the order of issue is known rather than hoped for.

import BBTestCore
import Foundation
import Testing

@testable import BBServiceKit

@Suite("Service lanes", .serialized)
struct ServiceLaneTests {

  private func registry() async -> ServiceRegistry<TestContext> {
    let registry = ServiceRegistry(host: TestContext(recorder: LifecycleRecorder()))
    await registry.register(DatabaseService.self)
    return registry
  }

  private let id = DatabaseService.id

  /// Returns once an operation newer than `ticket` is the last one in the lane.
  private func waitForIssue(
    after ticket: UInt64?, in registry: ServiceRegistry<TestContext>
  ) async throws -> UInt64 {
    try await waitFor("the next operation to be queued") {
      let current = await registry.laneTicket(id)
      return current != ticket ? current : nil
    }
  }

  @Test("Operations run in the order they were issued, whatever their callers' priorities")
  func issueOrder() async throws {
    let registry = await registry()
    let order = LifecycleRecorder()
    let gate = Gate()
    let id = id

    let first = Task {
      await registry.serialized(id) {
        await gate.wait()
        await order.record("first")
      }
    }
    var ticket = try await waitForIssue(after: nil, in: registry)
    let second = Task(priority: .background) {
      await registry.serialized(id) { await order.record("second") }
    }
    ticket = try await waitForIssue(after: ticket, in: registry)
    let third = Task(priority: .high) {
      await registry.serialized(id) { await order.record("third") }
    }
    _ = try await waitForIssue(after: ticket, in: registry)

    await gate.open()
    await first.value
    await second.value
    await third.value
    #expect(await order.snapshot() == ["first", "second", "third"])
    await registry.settled()
    #expect(await registry.laneTicket(id) == nil)
  }

  @Test("A caller canceled while its operation is queued does not drop it")
  func queuedOperationSurvivesItsCaller() async throws {
    let registry = await registry()
    let order = LifecycleRecorder()
    let gate = Gate()
    let id = id

    let first = Task {
      await registry.serialized(id) {
        await gate.wait()
        await order.record("first")
      }
    }
    let ticket = try await waitForIssue(after: nil, in: registry)
    let queued = Task {
      await registry.serialized(id) {
        await order.record(Task.isCancelled ? "queued, canceled" : "queued")
      }
    }
    _ = try await waitForIssue(after: ticket, in: registry)
    queued.cancel()

    await gate.open()
    await first.value
    await queued.value
    #expect(await order.snapshot() == ["first", "queued"])
  }

  @Test("A caller canceled while its operation runs does not cancel it")
  func runningOperationSurvivesItsCaller() async throws {
    let registry = await registry()
    let order = LifecycleRecorder()
    let entered = Gate()
    let proceed = Gate()
    let id = id

    let running = Task {
      await registry.serialized(id) {
        await entered.open()
        await proceed.wait()
        await order.record(Task.isCancelled ? "canceled underneath" : "ran to the end")
      }
    }
    await entered.wait()
    running.cancel()
    await proceed.open()
    await running.value
    #expect(await order.snapshot() == ["ran to the end"])
  }
}
