//  MoveToApplicationsOffer
//  Whether the app asks to move itself to Applications at launch, and what it says.
//
//  Asked before the server starts, of a person, and of nobody else. The launch agent never
//  runs a temporary copy, since `LaunchAtLogin` refuses to register one. A launch with
//  command-line options is a script or a headless server with nobody to answer a dialog, and
//  a dialog there is a process that waits forever; that launch is logged instead.
//
//  Declining starts the server from where it is. Nothing breaks this launch; what does not
//  work is launch at login, whose row says why, and updates. So it is asked on every launch
//  from a temporary place, and never remembered.

import BBSystem

package enum MoveToApplicationsOffer {

  /// Whether to ask. Nil `location` is a copy that is fine where it is.
  package static func shouldOffer(
    location: AppLocation.Unsuitable?, isAgentProcess: Bool, hasCommandLineOptions: Bool
  ) -> Bool {
    location != nil && !isAgentProcess && !hasCommandLineOptions
  }

  package static let title = "Move BlueBubbles to the Applications folder?"
  package static let moveButton = "Move to Applications"
  package static let declineButton = "Not Now"
  package static let failureTitle = "BlueBubbles could not be moved to Applications"

  /// The explanation under the title: where it runs from, what that costs, and what moving
  /// replaces.
  package static func message(
    location: AppLocation.Unsuitable, replacing: ApplicationMover.InstalledCopy?
  ) -> String {
    let place =
      switch location {
      case .translocated:
        "BlueBubbles is running from a temporary copy macOS made of a downloaded app, which "
          + "is gone the next time it opens."
      case .readOnlyVolume:
        "BlueBubbles is running from the disk image, which goes away when it is ejected."
      }
    let cost = "From there it cannot start at login or install updates."
    guard let replacing else { return "\(place) \(cost)" }
    let installed =
      replacing.version.map { "The copy already in Applications (version \($0))" }
      ?? "The copy already in Applications"
    return "\(place) \(cost)\n\n\(installed) will be moved to the Trash."
  }
}
