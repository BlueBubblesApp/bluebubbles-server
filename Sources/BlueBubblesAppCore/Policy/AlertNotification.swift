//  AlertNotification
//  Which alerts become a macOS notification, what one says, and which of the alert's buttons
//  it carries.
//
//  The drawer is seen only by someone looking at the window, and the server runs from the menu
//  bar, so an alert raised while the app was in the background reached nobody but the Dock
//  badge. An alert of warning severity or worse is posted as a notification too, and so is an
//  assistant's send (`MCPAlertCode.sent`), which is information but the one thing an assistant
//  does that cannot be taken back. Other information (an index finished, an update found,
//  which the updater announces itself) stays in the drawer.
//
//  The buttons are the alert's own, titled as in the drawer (`AlertAction.title`), and a press
//  runs the code the drawer's button runs. Each declares what it does without the window:
//
//  - **Opens something in the app** (a settings page, the logs, an integration's page, the
//    updater's window): brings the app forward.
//  - **Changes the server** with nobody looking at it (Unblock re-admits an address the server
//    locked out; Restart Server and Relaunch drop every client's connection): asks for the Mac
//    to be unlocked first, so a notification on a locked screen cannot do it.
//  - **Retries a service or opens a link**: runs where it is, and needs neither.
//
//  Posted for an alert that arrives while the app is attached, once: `AlertsModel` announces
//  an alert the first time it sees its id, and a repeat coalesces onto that id. The alerts the
//  drawer is seeded with at launch are history and are never posted.
//
//  The notification says what the alert says, and that text is shown and never logged, as the
//  alert's is. Posting is silent when the Notifications permission was never granted: the
//  drawer is the definitive record, and the Permissions page already shows the grant.

import BBBuiltIns
import BBDiagnostics
import Foundation
import UserNotifications

package enum AlertNotification {

  /// What pressing a button needs from the Mac before it runs.
  package enum Requirement: Equatable, Sendable {
    /// Runs without bringing the app forward.
    case none
    /// Brings the app forward, because the button opens something in it.
    case foreground
    /// Asks for the Mac to be unlocked, because the button changes the server unseen.
    case unlockedMac
  }

  /// One of a notification's buttons.
  package struct Button: Equatable, Sendable {
    /// `<index>.<wire name>`: the alert's own action at that index, checked against
    /// its identifier when pressed, so a button never runs a different action than it named.
    package let identifier: String
    package let title: String
    package let requirement: Requirement
  }

  /// What a notification for an alert says.
  package struct Content: Equatable, Sendable {
    package let identifier: String
    package let title: String
    package let body: String
    package let buttons: [Button]

    /// The category the buttons are registered under: the same set of buttons is one
    /// category, and a different set another, because a category's actions are fixed.
    package var category: String {
      Self.categoryPrefix
        + buttons.map { "\($0.identifier)=\($0.title)" }.joined(separator: "|")
    }

    static let categoryPrefix = "app.bluebubbles.alert-buttons."
  }

  static let identifierPrefix = "app.bluebubbles.alert."

  /// Whether an alert is posted at all.
  package static func isPosted(_ alert: UserAlert) -> Bool {
    alert.severity >= .warning || alert.diagnostics?.code == MCPAlertCode.sent
  }

  /// The notification for an alert, or nil for one that stays in the drawer.
  ///
  /// One identifier per alert, so two alerts are two notifications: a shared identifier would
  /// replace the first with the second, which is the coalescing the alert center does only
  /// for a repeat of the same alert.
  package static func content(for alert: UserAlert) -> Content? {
    guard isPosted(alert) else { return nil }
    return Content(
      identifier: identifierPrefix + alert.id.uuidString,
      title: alert.title, body: alert.body,
      buttons: alert.actions.enumerated().map { button(for: $1, at: $0) })
  }

  /// The button for the alert's action at `index`.
  package static func button(for action: AlertAction, at index: Int) -> Button {
    Button(
      identifier: "\(index).\(action.wireName)", title: action.title,
      requirement: requirement(of: action))
  }

  /// What a button needs from the Mac; see the header.
  ///
  /// Switched exhaustively with no `default`, so a new action has to say which it is.
  package static func requirement(of action: AlertAction) -> Requirement {
    switch action {
    case .openSettings, .openLogs, .installTool, .installUpdate: .foreground
    case .unblock, .restartServer, .relaunch: .unlockedMac
    case .retry, .openURL: .none
    }
  }

  /// The alert a notification was posted for, from its identifier.
  package static func alertID(fromNotification identifier: String) -> UUID? {
    guard identifier.hasPrefix(identifierPrefix) else { return nil }
    return UUID(uuidString: String(identifier.dropFirst(identifierPrefix.count)))
  }

  /// Which of the alert's actions a pressed button names, or nil when it names none of them:
  /// a button from a notification posted before the alert changed, or an identifier this
  /// code never made.
  package static func actionIndex(pressed identifier: String, in alert: UserAlert) -> Int? {
    let parts = identifier.split(separator: ".", maxSplits: 1)
    guard parts.count == 2, let index = Int(parts[0]), alert.actions.indices.contains(index),
      alert.actions[index].wireName == parts[1]
    else { return nil }
    return index
  }

  // MARK: - Posting

  /// The categories registered so far, all of them, because registering replaces the set.
  @MainActor private static var categories: [String: UNNotificationCategory] = [:]

  /// Posts the notification for `alert` if it is posted at all.
  ///
  /// `UNUserNotificationCenter.current()` raises an exception no Swift code can catch in a
  /// process with no bundle identifier, which is how the app runs from `swift run`; such a
  /// run posts nothing.
  @MainActor
  package static func post(
    for alert: UserAlert, bundleIdentifier: String? = Bundle.main.bundleIdentifier
  ) {
    guard bundleIdentifier != nil, let content = content(for: alert) else { return }
    let center = UNUserNotificationCenter.current()
    if !content.buttons.isEmpty, categories[content.category] == nil {
      categories[content.category] = UNNotificationCategory(
        identifier: content.category,
        actions: content.buttons.map {
          UNNotificationAction(
            identifier: $0.identifier, title: $0.title, options: options(for: $0.requirement))
        },
        intentIdentifiers: [])
      center.setNotificationCategories(Set(categories.values))
    }
    let notification = UNMutableNotificationContent()
    notification.title = content.title
    notification.body = content.body
    if !content.buttons.isEmpty { notification.categoryIdentifier = content.category }
    // The failure is the permission never having been granted, which the Permissions page
    // already shows; there is nobody else to tell.
    center.add(
      UNNotificationRequest(identifier: content.identifier, content: notification, trigger: nil))
  }

  /// Withdraws the notification for an alert the server took back or the person dismissed.
  @MainActor
  package static func withdraw(
    _ ids: [UUID], bundleIdentifier: String? = Bundle.main.bundleIdentifier
  ) {
    guard bundleIdentifier != nil, !ids.isEmpty else { return }
    UNUserNotificationCenter.current().removeDeliveredNotifications(
      withIdentifiers: ids.map { identifierPrefix + $0.uuidString })
  }

  private static func options(for requirement: Requirement) -> UNNotificationActionOptions {
    switch requirement {
    case .none: []
    case .foreground: [.foreground]
    case .unlockedMac: [.authenticationRequired]
    }
  }
}
