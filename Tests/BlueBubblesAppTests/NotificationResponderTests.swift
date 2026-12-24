//  NotificationResponderTests
//  What a click on one of the app's notifications, or one of its buttons, does.
//
//  Driven through `respond(toNotification:action:)` with the identifiers the system hands the
//  delegate, against a real `AlertsModel` following a real `AlertCenter`, and a window step
//  that records the call instead of opening one.

import BBDiagnostics
import BBTestCore
import BlueBubblesAppCore
import Foundation
import Testing
import UserNotifications

@testable import BlueBubblesApp

@Suite("Notification responder")
@MainActor
struct NotificationResponderTests {

  private final class WindowCalls {
    var count = 0
  }

  /// A model whose drawer holds `alert`, and a responder over it.
  private func responder(
    holding alert: UserAlert
  ) async throws -> (NotificationResponder, AppModel, WindowCalls) {
    let center = AlertCenter()
    let model = AppModel()
    model.alerts.attach(center)
    await center.raise(alert)
    try await waitUntil("the alert to reach the drawer") {
      model.alerts.items.contains { $0.id == alert.id }
    }
    let calls = WindowCalls()
    return (NotificationResponder(model: model, showWindow: { calls.count += 1 }), model, calls)
  }

  private static func alert(_ actions: [AlertAction]) -> UserAlert {
    UserAlert(
      severity: .error, title: "A title", body: "A body", source: .integrations,
      actions: actions)
  }

  private static func identifier(_ alert: UserAlert) throws -> String {
    try #require(AlertNotification.content(for: alert)).identifier
  }

  @Test("A click opens the window with the drawer showing")
  func clickOpensTheDrawer() async throws {
    let alert = Self.alert([.openLogs])
    let (responder, model, calls) = try await responder(holding: alert)
    await responder.respond(
      toNotification: try Self.identifier(alert), action: UNNotificationDefaultActionIdentifier)
    #expect(model.alerts.isDrawerPresented)
    #expect(calls.count == 1)
    #expect(model.selection == .home)
    await model.alerts.detach()
  }

  @Test("A button runs the drawer's action, and one that opens a page brings the app forward")
  func buttonRunsTheAction() async throws {
    let alert = Self.alert([.retry(service: "Cloudflare"), .openLogs])
    let (responder, model, calls) = try await responder(holding: alert)
    await responder.respond(toNotification: try Self.identifier(alert), action: "1.open-logs")
    #expect(model.selection == .logs)
    #expect(calls.count == 1)
    #expect(!model.alerts.isDrawerPresented)
    // Acting on it is having seen it, as in the drawer.
    try await waitUntil("the alert to be marked read") {
      model.alerts.items.first { $0.id == alert.id }?.readAt != nil
    }
    await model.alerts.detach()
  }

  @Test("A button that no longer matches the alert shows the drawer instead of acting")
  func staleButtonFallsBackToTheDrawer() async throws {
    let alert = Self.alert([.openLogs])
    let (responder, model, _) = try await responder(holding: alert)
    await responder.respond(toNotification: try Self.identifier(alert), action: "0.retry")
    #expect(model.selection == .home)
    #expect(model.alerts.isDrawerPresented)
    await model.alerts.detach()
  }

  @Test("Dismissing it, or a notification that is not ours, does nothing")
  func dismissAndForeignDoNothing() async throws {
    let alert = Self.alert([.openLogs])
    let (responder, model, calls) = try await responder(holding: alert)
    await responder.respond(
      toNotification: try Self.identifier(alert), action: UNNotificationDismissActionIdentifier)
    await responder.respond(
      toNotification: "someone.else", action: UNNotificationDefaultActionIdentifier)
    #expect(calls.count == 0)
    #expect(!model.alerts.isDrawerPresented)
    await model.alerts.detach()
  }
}
