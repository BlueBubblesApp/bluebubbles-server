//  MCPSendBanner
//  The macOS notification the app posts when an assistant sends a message.
//
//  The server announces each send through the alert center, which is the only path a
//  headless server has. The app is where a banner can be posted, under the app's own
//  Notifications permission, so it posts one for each of those alerts as it arrives: a send
//  is the one thing an assistant does that cannot be taken back, and the drawer is only seen
//  by someone already looking at the window.
//
//  Which alert is a send is decided by its diagnostics code (`MCPAlertCode.sent`, the one
//  the service raises it under), never by its wording. The banner says what the alert says: the body names the
//  token and the chat, and it is shown and never logged.
//
//  Posting is silent when the permission was never granted. The alert in the drawer is the
//  definitive record; this is the auxiliary one. Granting it is the Notifications row under
//  Settings, Permissions.

import BBBuiltIns
import BBDiagnostics
import Foundation
import UserNotifications

package enum MCPSendBanner {

  /// What the banner says.
  package struct Content: Equatable {
    package let identifier: String
    package let title: String
    package let body: String
  }

  /// The banner for an alert, or nil for an alert that is not an assistant's send.
  ///
  /// One identifier per alert, so two sends are two banners: a shared identifier would
  /// replace the first with the second, which is the coalescing the alert itself refuses.
  package static func content(for alert: UserAlert) -> Content? {
    guard alert.diagnostics?.code == MCPAlertCode.sent else { return nil }
    return Content(
      identifier: "app.bluebubbles.mcp-send.\(alert.id.uuidString)",
      title: alert.title, body: alert.body)
  }

  /// Posts the banner for `alert` if it is a send.
  ///
  /// `UNUserNotificationCenter.current()` raises an exception no Swift code can catch in a
  /// process with no bundle identifier, which is how the app runs from `swift run`; such a
  /// run posts nothing.
  @MainActor
  package static func post(
    for alert: UserAlert, bundleIdentifier: String? = Bundle.main.bundleIdentifier
  ) {
    guard bundleIdentifier != nil, let content = content(for: alert) else { return }
    let notification = UNMutableNotificationContent()
    notification.title = content.title
    notification.body = content.body
    // The failure is the permission never having been granted, which the Permissions page
    // already shows; there is nobody else to tell.
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(
        identifier: content.identifier, content: notification, trigger: nil))
  }
}
