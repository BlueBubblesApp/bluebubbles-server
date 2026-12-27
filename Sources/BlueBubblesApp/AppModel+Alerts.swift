//  AppModel+Alerts
//  Carrying out an alert's remedy, from the drawer's button or a notification's.
//
//  On the model rather than the drawer's view, because the drawer is not the only place the
//  button is pressed: a notification posted while the app was in the background carries the
//  same buttons (`AlertNotification`), and its press arrives at `NotificationResponder` with
//  no view in sight. One function, so the two buttons cannot do two different things.

import AppKit
import BBDiagnostics
import BBServiceKit
import BlueBubblesAppCore

extension AppModel {

  /// Carries out `action` from `alert`, and says whether it moved the window to a page, so the
  /// drawer can close itself over the page it opened.
  ///
  /// Deliberately exhaustive over `AlertAction` with no `default`: adding a case should fail to
  /// compile here rather than render a button that does nothing.
  @discardableResult
  func perform(_ action: AlertAction, on alert: UserAlert) async -> Bool {
    // Acting on an alert is the strongest possible statement that it has been seen, so it
    // does not also need clicking. This is most of why the toggle rarely has to be touched:
    // the alerts carrying a remedy mark themselves off as you work through them.
    await alerts.setRead(alert.id, true)

    switch action {
    case .openSettings(let destination):
      navigate(to: AlertActionRouting.route(for: destination))
      return true

    case .openLogs:
      navigate(to: .page(.logs))
      return true

    case .retry(let service):
      // The alert carries the service as text; it becomes an identifier here, once.
      await restartService(ServiceIdentifier(service))

    case .openURL(let url):
      NSWorkspace.shared.open(url)

    case .relaunch:
      await relaunch()

    case .restartServer:
      await restart()

    case .unblock(let address):
      await accessControl.unblock(address: address)

    case .installTool(let id):
      // To the page that offers the install, rather than installing from here. A
      // notification is where someone finds out; downloading 38 MB because they tapped
      // a button on a notice is not what that button should mean.
      guard let manifest = IntegrationCatalog.manifestDeclaring(tool: id) else { return false }
      navigate(to: .service(manifest.id))
      return true

    case .installUpdate:
      // Sparkle's window, not a download from here: the release notes and the choice
      // to skip belong on that window, and this button only brings it forward.
      updater.checkForUpdates()
    }
    return false
  }
}
