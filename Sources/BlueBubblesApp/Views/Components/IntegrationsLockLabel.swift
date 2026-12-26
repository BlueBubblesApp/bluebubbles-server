//  IntegrationsLockLabel
//  Why a choice on an integrations page is grayed out: `IntegrationsLocked` beside a padlock.
//
//  One view, so a frozen switch, the frozen connection method menu and setup's frozen cards
//  give the reason the same way. A frozen control with no reason reads as a broken app.

import BlueBubblesAppCore
import SwiftUI

struct IntegrationsLockLabel: View {

  private let lock: IntegrationsLocked

  init(_ lock: IntegrationsLocked) { self.lock = lock }

  var body: some View {
    Label(lock.body, systemImage: "lock")
      .font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }
}
