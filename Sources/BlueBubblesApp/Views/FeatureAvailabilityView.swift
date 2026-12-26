//  FeatureAvailabilityView
//  What iMessage features this Mac can do, and what would unlock the rest.
//
//  ENTIRELY DERIVED from `PrivateAPICapability.all`. Nothing here names a feature, a version
//  or a count: add a capability to the catalog and it appears in the right group, under the
//  right heading, with no view edited. That is the point: the list will keep growing, and a
//  screen that has to be updated alongside it is a screen that will eventually be wrong.
//
//  WHAT EACH ROW SAYS is `PrivateAPICapability.assess`'s answer for `CapabilityConditions`, the
//  value `GET /api/v2/server/capabilities` decides from: the running helper's report before
//  the version table. A feature the table promises and this Mac's Messages lacks is listed
//  under its own heading, not with a checkmark the API would contradict.
//
//  TWO THINGS GATE A FEATURE, and the difference decides what this screen is for:
//
//     the Private API   off or not injected, and NONE of this works: every capability
//                       here goes through the helper. Fixable by the user, today.
//     the macOS version fixable only by upgrading, and sometimes not worth it.
//
//  So it renders two different pages. With the helper connected it answers "what can I do",
//  which is a list of what works and what a newer macOS would add. Without it, it answers
//  "what am I missing", which is the whole catalog, because that is what setting the Private
//  API up would buy, and a page that just said "not connected" would be hiding the reason
//  anyone would bother.
//
//  The vocabulary is deliberately the user's, not this codebase's. Somebody reading this is
//  deciding whether to set the Private API up or upgrade macOS: they are not looking up a
//  selector. The catalog's copy is checked by a test for exactly that, so a class name cannot
//  reach this screen even by accident.
//
//  What is NOT here, also deliberately: anything this port has laddered onto an older
//  spelling. Those work on every supported release, so they are not something an upgrade
//  buys, and listing them would advertise one that gains nothing.

import BBPrivateAPI
import BBPrivateAPICatalog
import BlueBubblesAppCore
import SwiftUI

struct FeatureAvailabilityView: View {

  /// The state the page is in (`AppModel.privateAPIPresence`), handed down by the page so the
  /// SIP note and the status card under this card are decided from the same value.
  let presence: PrivateAPIPresence
  /// What each row is assessed against (`AppModel.featureConditions(on:)`): the same value the
  /// capabilities route decides from, so a row and the API say the same thing.
  let conditions: CapabilityConditions

  var body: some View {
    SettingsSection(title, subtitle: subtitle) {
      CollapsibleFeatureList(entries: entries)
        // The Private API coming up mid-session swaps one list for a different one, so the
        // fold resets rather than carrying over how far the previous list had been opened.
        .id(listIdentity)
    } trailing: {
      trailing
    }
  }

  // MARK: - What state to draw

  private var isConnected: Bool { presence.showsAvailableFeatures }

  private var macOSMajor: Int { PrivateAPICapability.currentMacOSMajor }

  private var entries: [FeatureListEntry] {
    PrivateAPICapability.listing(conditions, privateAPIConnected: isConnected)
  }

  private var listIdentity: String { "\(macOSMajor)-\(isConnected)" }

  private var title: String {
    isConnected ? "iMessage features" : "What the Private API adds"
  }

  private var subtitle: String {
    guard isConnected else {
      return
        "None of these work until the Private API is set up. It is what lets this server "
        + "reach the parts of iMessage Apple does not expose."
    }
    return entries.hasRowsBeyondThisMac
      ? "Everything at the top works today. Further down is what this Mac cannot do."
      : "Everything this server supports is available on your Mac."
  }

  private var trailing: some View {
    Text(PrivateAPICapability.releaseName(macOSMajor))
      .font(.subheadline.weight(.medium))
      .foregroundStyle(.secondary)
  }
}
