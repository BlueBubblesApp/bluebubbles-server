//  AlertActionRouting
//  Where an alert's `.openSettings(_:)` actually goes.
//
//  Extracted from the view so it can be asserted without a SwiftUI host. The destination is
//  an enum declared beside the alert, so this switch is exhaustive: a case added there does
//  not compile until it lands on a page here, which is the failure this file was extracted to
//  prevent: a button that appears to work and does not.
//
//  See `docs/AUTH.md`.

import BBBuiltIns
import BBDiagnostics

package enum AlertActionRouting {

  /// Where a remedy button lands: a page, or a tab within Settings.
  ///
  /// A tab rather than the page for the sections that became tabs: "Open Permissions" that
  /// lands on Settings/General is a button that appears to work and does not.
  package static func route(for destination: AlertDestination) -> Route {
    switch destination {
    case .settings: .page(.settings)
    case .security: .settings(.security)
    case .features: .settings(.general)
    case .permissions: .settings(.permissions)
    case .webhooks: .page(.webhooks)
    case .push: .page(.firebase)
    case .mcpServer: .service(BuiltInManifests.ID.mcp)
    }
  }
}
