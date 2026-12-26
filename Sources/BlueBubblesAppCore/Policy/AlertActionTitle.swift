//  AlertActionTitle
//  What an alert's button says, in the drawer and on a notification alike.
//
//  Phrased as the ACTION, not the subject: "Unblock 1.2.3.4" rather than "Security", so the
//  button is readable without re-reading the alert. One place, so the drawer and the
//  notification cannot name the same action two ways.

import BBDiagnostics

extension AlertAction {

  /// The button's title.
  package var title: String {
    switch self {
    case .openSettings(let destination): "Open \(destination.label)"
    case .openLogs: "View Logs"
    case .restartServer: "Restart Server"
    case .retry(let service): "Retry \(service)"
    case .openURL: "Open Link"
    case .relaunch: "Relaunch"
    case .unblock(let address): "Unblock \(address)"
    case .installTool(let id): "Install \(id)"
    case .installUpdate: "Install Update"
    }
  }
}
