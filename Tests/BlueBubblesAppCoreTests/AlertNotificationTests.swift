//  AlertNotificationTests
//  Which alerts become a macOS notification, and what its buttons are allowed to do.
//
//  The posting itself needs a bundled app and the Notifications permission, so what is held
//  here is every decision the post is made of: whether, what it says, and each button.

import BBBuiltIns
import BBCore
import BBDiagnostics
import BlueBubblesAppCore
import Foundation
import Testing

@Suite("Alert notifications")
struct AlertNotificationTests {

  private static func alert(
    _ severity: Severity, code: String? = nil, actions: [AlertAction] = []
  ) -> UserAlert {
    UserAlert(
      severity: severity, title: "A title", body: "A body", source: .integrations,
      diagnostics: code.map { Diagnostics(code: $0) }, actions: actions)
  }

  @Test("A warning or worse is posted, and other information stays in the drawer")
  func severityDecides() {
    for severity in Severity.allCases {
      #expect(
        AlertNotification.isPosted(Self.alert(severity)) == (severity >= .warning),
        "\(severity)")
    }
  }

  @Test("An assistant's send is posted although it is information")
  func sendIsPosted() {
    #expect(AlertNotification.isPosted(Self.alert(.info, code: MCPAlertCode.sent)))
    #expect(!AlertNotification.isPosted(Self.alert(.info, code: "proxy.down")))
  }

  @Test("The notification says what the alert says, and names the alert it came from")
  func contentNamesItsAlert() throws {
    let alert = Self.alert(.error)
    let content = try #require(AlertNotification.content(for: alert))
    #expect(content.title == alert.title)
    #expect(content.body == alert.body)
    #expect(AlertNotification.alertID(fromNotification: content.identifier) == alert.id)
    // Two alerts are two notifications, never one replacing the other.
    let other = try #require(AlertNotification.content(for: Self.alert(.error)))
    #expect(other.identifier != content.identifier)
  }

  @Test("A notification that is not an alert's names no alert")
  func foreignIdentifiers() {
    #expect(AlertNotification.alertID(fromNotification: "bluebubbles.update-available") == nil)
    #expect(AlertNotification.alertID(fromNotification: "app.bluebubbles.alert.nope") == nil)
  }

  @Test("The buttons are the alert's actions, in order, titled as in the drawer")
  func buttonsMirrorActions() throws {
    let actions: [AlertAction] = [.openLogs, .unblock(address: "198.51.100.7")]
    let content = try #require(
      AlertNotification.content(for: Self.alert(.warning, actions: actions)))
    #expect(content.buttons.map(\.title) == ["View Logs", "Unblock 198.51.100.7"])
    #expect(content.buttons.map(\.identifier) == ["0.open-logs", "1.unblock"])
  }

  /// Every case, so a new action is decided here as well as in the switch.
  @Test("A button that changes the server unseen asks for the Mac to be unlocked")
  func requirements() throws {
    let expected: [(AlertAction, AlertNotification.Requirement)] = [
      (.openSettings(.security), .foreground),
      (.openLogs, .foreground),
      (.installTool(id: "cloudflared"), .foreground),
      (.installUpdate, .foreground),
      (.unblock(address: "198.51.100.7"), .unlockedMac),
      (.restartServer, .unlockedMac),
      (.relaunch, .unlockedMac),
      (.retry(service: "Cloudflare"), .none),
      (.openURL(try #require(URL(string: "https://example.com"))), .none),
    ]
    for (action, requirement) in expected {
      #expect(AlertNotification.requirement(of: action) == requirement, "\(action)")
    }
  }

  @Test("A pressed button runs only the action it named")
  func pressedButtonIsChecked() {
    let alert = Self.alert(.warning, actions: [.openLogs, .restartServer])
    #expect(AlertNotification.actionIndex(pressed: "0.open-logs", in: alert) == 0)
    #expect(AlertNotification.actionIndex(pressed: "1.restart-server", in: alert) == 1)
    // The index is right and the action is not: the alert changed since it was posted.
    #expect(AlertNotification.actionIndex(pressed: "1.open-logs", in: alert) == nil)
    #expect(AlertNotification.actionIndex(pressed: "2.open-logs", in: alert) == nil)
    #expect(AlertNotification.actionIndex(pressed: "open-logs", in: alert) == nil)
    #expect(AlertNotification.actionIndex(pressed: "-1.open-logs", in: alert) == nil)
  }

  @Test("The same buttons share a category, and different ones do not")
  func categories() throws {
    func category(_ actions: [AlertAction]) throws -> String {
      try #require(AlertNotification.content(for: Self.alert(.error, actions: actions))).category
    }
    #expect(try category([.openLogs]) == category([.openLogs]))
    #expect(try category([.openLogs]) != category([.restartServer]))
    #expect(try category([.retry(service: "ngrok")]) != category([.retry(service: "zrok")]))
  }

  @Test("A process with no bundle identifier posts and withdraws nothing, and does not trap")
  @MainActor
  func needsABundle() {
    AlertNotification.post(for: Self.alert(.critical), bundleIdentifier: nil)
    AlertNotification.withdraw([UUID()], bundleIdentifier: nil)
  }
}
