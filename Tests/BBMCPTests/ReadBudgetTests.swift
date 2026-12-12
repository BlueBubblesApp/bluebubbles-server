//  ReadBudgetTests
//  The hourly read budget, with the clock moved by hand.

import BBCore
import BBMCP
import Foundation
import Testing

@Suite("MCP read budget")
struct ReadBudgetTests {

  @Test("The standard budget is a thousand messages an hour")
  func standard() async {
    let budget = MCPReadBudget()
    #expect(budget.limit == 1_000)
    #expect(await budget.remaining(for: "a") == 1_000)
  }

  @Test("A reservation is granted up to what is left, then nothing")
  func reserve() async {
    let budget = MCPReadBudget(limit: 100, clock: ManualClock())
    #expect(await budget.reserve(60, for: "a") == 60)
    #expect(await budget.reserve(60, for: "a") == 40)
    #expect(await budget.reserve(1, for: "a") == 0)
    #expect(await budget.remaining(for: "a") == 0)
    #expect(await budget.reserve(-5, for: "a") == 0)
  }

  @Test("Each token has its own budget")
  func perClient() async {
    let budget = MCPReadBudget(limit: 10, clock: ManualClock())
    #expect(await budget.reserve(10, for: "a") == 10)
    #expect(await budget.remaining(for: "b") == 10)
  }

  @Test("What a page did not use is handed back, never more than was taken")
  func refund() async {
    let budget = MCPReadBudget(limit: 100, clock: ManualClock())
    _ = await budget.reserve(50, for: "a")
    await budget.refund(47, for: "a")
    #expect(await budget.remaining(for: "a") == 97)
    await budget.refund(500, for: "a")
    #expect(await budget.remaining(for: "a") == 100)
    await budget.refund(5, for: "never-seen")
    #expect(await budget.remaining(for: "never-seen") == 100)
  }

  @Test("The window rolls: what was read comes back an hour after it was read")
  func rollingWindow() async {
    let clock = ManualClock()
    let budget = MCPReadBudget(limit: 100, clock: clock)
    _ = await budget.reserve(70, for: "a")
    clock.advance(by: 1_800.0)
    _ = await budget.reserve(30, for: "a")
    #expect(await budget.remaining(for: "a") == 0)

    // An hour after the first read, only the first read has aged out.
    clock.advance(by: 1_801.0)
    #expect(await budget.remaining(for: "a") == 70)
    clock.advance(by: 1_800.0)
    #expect(await budget.remaining(for: "a") == 100)
  }

  @Test("Concurrent reservations never grant more than the budget")
  func concurrentReservations() async {
    let budget = MCPReadBudget(limit: 100, clock: ManualClock())
    let granted = await withTaskGroup(of: Int.self) { group in
      for _ in 0..<40 { group.addTask { await budget.reserve(7, for: "a") } }
      return await group.reduce(0, +)
    }
    #expect(granted == 100)
  }
}
