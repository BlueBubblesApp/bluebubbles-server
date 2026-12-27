//  PageModelsTests
//  The page models views build, wired once in `PageModels`, read against a running server
//  and against none.
//
//  Each list page read the server through a `static func read(_ model: AppModel)` of its own,
//  where a test could not reach it: a door pointed at the wrong facade, or one that turned "no
//  server" into an empty list, showed up only on screen. Built in one place now, so each
//  factory is driven here against `StubServer`: with the server up every read lands (or is nil
//  where the stub has no Messages database), and with it stopped every read is nil, which
//  `ScreenModel` draws as nothing rather than as a failure.

import BBAudit
import BBCore
import BBSettings
import Foundation
import Testing

@testable import BlueBubblesApp
@testable import BlueBubblesAppCore
@testable import BlueBubblesServerCore

@Suite("Page model wiring")
@MainActor
struct PageModelsTests {

  private static func model() -> AppModel {
    AppModel(
      factory: ServerFactory(
        acquireInstanceLock: {},
        prepareStorage: { _ in try await StubServer.storage() },
        migrationStatus: { _ in MigrationStatus(steps: []) },
        build: { storage, _ in try await StubServer.build(over: storage) }),
      launchOptions: LaunchOptions(), host: RecordedEffects().effects,
      startMinimizedWindow: StartMinimizedWindow(minimize: { _ in false }, restore: {}))
  }

  private static func isLoaded<Value>(_ screen: ScreenModel<Value>) -> Bool {
    if case .loaded = screen.state { return true }
    return false
  }

  private static func isIdle<Value>(_ screen: ScreenModel<Value>) -> Bool {
    if case .idle = screen.state { return true }
    return false
  }

  @Test("With the server running, every list page's read lands")
  func readsLandWhileRunning() async throws {
    let model = Self.model()
    model.beginStart()
    await model.settleStart()
    #expect(model.phase == .running)
    let pages = model.pages

    let scheduled = pages.scheduledMessages()
    await scheduled.reload()
    #expect(scheduled.state.value?.isEmpty == true, "the stub has nothing scheduled")

    let webhooks = pages.webhooks()
    await webhooks.reload()
    #expect(webhooks.state.value?.isEmpty == true)

    let devices = pages.pushDevices()
    await devices.reload()
    #expect(devices.state.value?.isEmpty == true)

    let tokens = pages.mcpTokens()
    await tokens.reload()
    #expect(Self.isLoaded(tokens))

    let audit = pages.auditLog()
    await audit.screen.reload()
    #expect(Self.isLoaded(audit.screen), "the audit table is in app.db, which the stub opens")

    let listener = pages.httpListener()
    await listener.reload()
    #expect(
      listener.state.value?.bindAddress == (try await model.settings.get(Settings.bindAddress)))

    // The stub's secrets are in memory, and the door says so rather than naming a keychain:
    // the answer comes from the server's own store, not from the app guessing.
    let keychain = pages.keychainStatus()
    await keychain.reload()
    #expect(keychain.state.value == .memory)

    // The contact page reads through the interfaces, which need `chat.db`; the stub has none,
    // so the read is "nothing to read", never a failure.
    let contacts = pages.contacts()
    await contacts.screen.reload()
    #expect(contacts.screen.problem == nil)

    await model.stop()
  }

  @Test("With no server, a list page's read is nothing, not a failure")
  func readsAreNilWithoutAServer() async {
    let pages = Self.model().pages

    let scheduled = pages.scheduledMessages()
    await scheduled.reload()
    #expect(Self.isIdle(scheduled))

    let webhooks = pages.webhooks()
    await webhooks.reload()
    #expect(Self.isIdle(webhooks))

    let devices = pages.pushDevices()
    await devices.reload()
    #expect(Self.isIdle(devices))

    let audit = pages.auditLog()
    await audit.screen.reload()
    #expect(Self.isIdle(audit.screen))

    // No server, no answer: idle, which the Security tab draws as still checking.
    let keychain = pages.keychainStatus()
    await keychain.reload()
    #expect(Self.isIdle(keychain))
  }

  @Test("The audit page's read asks for the query as it is when the read runs")
  func auditReadSeesTheCurrentQuery() async throws {
    var asked: [(AuditQuery, Int, Int)] = []
    let page = AuditLogPageModel { query, limit, offset in
      asked.append((query, limit, offset))
      return nil
    }
    page.query.category = .settings
    page.query.cursor.next()
    await page.screen.reload()

    let first = try #require(asked.first)
    #expect(first.0.categories == [.settings])
    #expect(first.1 == AuditLogQuery.pageSize)
    #expect(first.2 == AuditLogQuery.pageSize)
  }
}
