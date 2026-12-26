//  SwitchedOffMethodNotice
//  The chosen connection method is switched off, and the button that turns it on.
//
//  A connection method has no switch: choosing it is its control. So a method whose own entry
//  is in `disabled_services` read as selected on every screen, never started, and offered
//  nothing to press. `IntegrationsModel.isSelectedButOff` is the state; this is the way out of
//  it, drawn the same on the method's page, the Connection row and setup.
//
//  Its own view rather than a `FeatureDisabledNotice`, whose second button opens the
//  integration's page: here that is often the page the notice is on.

import BBServiceKit
import BlueBubblesAppCore
import SwiftUI

struct SwitchedOffMethodNotice: View {

  enum Placement {
    /// A card of its own on a page.
    case card
    /// Inside a card, or beside controls, that the screen already draws.
    case inline
  }

  let manifest: ServiceManifest
  let integrations: IntegrationsModel
  let placement: Placement

  var body: some View {
    // Draws nothing in any other state, so a screen places it unconditionally.
    if integrations.isSelectedButOff(manifest) {
      switch placement {
      case .card: ContentCard { notice }
      case .inline: notice
      }
    }
  }

  private var notice: some View {
    NoticeBody(
      symbol: "pause.circle.fill",
      title: "\(manifest.name) is switched off",
      tone: .attention,
      messages: [
        // Not "no address is published": the last one is still stored, and drawn below this.
        "It is your connection method, so clients may not be able to reach this server until "
          + "it is on."
      ] + (integrations.switchesLock.map { [$0.body] } ?? [])
    ) {
      // No button while the list is an override: it could only report that it did nothing.
      if integrations.switchesLock == nil {
        Button("Turn On \(manifest.name)") {
          Task { await integrations.switchOn(manifest) }
        }
        .buttonStyle(.borderedProminent)
        .padding(.top, 4)
      }
    }
    .padding(.vertical, 2)
  }
}
