//  NotificationResponder
//  The app's one handler for its own notifications: what a click or a button does.
//
//  An app has ONE notification-center delegate, and two things post here: the updater, for a
//  release it found, and the alerts (`AlertNotification`). Each claiming the delegate for
//  itself would leave the other's clicks going nowhere, and the updater only claimed it when it
//  started, so a build without it answered no click at all. So this is installed once, at
//  launch, and routes by the notification's identifier.
//
//  An alert's notification, clicked, opens the window with the drawer showing; a button runs
//  the drawer's own code (`AppModel.perform(_:on:)`), on the alert as the drawer has it now. A
//  button that names an action the alert no longer has, or an alert the drawer no longer
//  holds, falls back to the click: the person is shown what is there rather than having a
//  stale button act.

import AppKit
import BlueBubblesAppCore
import UserNotifications

@MainActor
final class NotificationResponder: NSObject, UNUserNotificationCenterDelegate {

  private let model: AppModel
  private let showWindow: @MainActor () -> Void

  /// - Parameter showWindow: Opens the main window and brings the app forward; a test passes
  ///   one that records the call instead.
  init(model: AppModel, showWindow: @escaping @MainActor () -> Void = bringForward) {
    self.model = model
    self.showWindow = showWindow
  }

  /// Becomes the delegate. Nothing in a process with no bundle identifier, which is how the
  /// app runs from `swift run`: `UNUserNotificationCenter.current()` raises an exception no
  /// Swift code can catch there.
  func install(bundleIdentifier: String? = Bundle.main.bundleIdentifier) {
    guard bundleIdentifier != nil else { return }
    UNUserNotificationCenter.current().delegate = self
  }

  /// Shown even while the app is frontmost: the window may be closed or behind another, and a
  /// banner over it is still gentler than a modal sheet.
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    [.banner, .list]
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
  ) async {
    // Read off the response here; it is not Sendable, and the strings are all the main actor
    // needs.
    let identifier = response.notification.request.identifier
    let action = response.actionIdentifier
    await respond(toNotification: identifier, action: action)
  }

  func respond(toNotification identifier: String, action: String) async {
    guard action != UNNotificationDismissActionIdentifier else { return }
    if identifier == SparkleUpdater.notificationIdentifier {
      model.updater.checkForUpdates()
      return
    }
    guard let id = AlertNotification.alertID(fromNotification: identifier) else { return }
    guard let alert = model.alerts.items.first(where: { $0.id == id }),
      let index = AlertNotification.actionIndex(pressed: action, in: alert)
    else {
      showDrawer()
      return
    }
    let pressed = alert.actions[index]
    if AlertNotification.requirement(of: pressed) == .foreground { showWindow() }
    await model.perform(pressed, on: alert)
  }

  private func showDrawer() {
    showWindow()
    model.alerts.isDrawerPresented = true
  }

  static func bringForward() {
    MainWindowOpener.open()
    NSApplication.shared.activate(ignoringOtherApps: true)
  }
}
