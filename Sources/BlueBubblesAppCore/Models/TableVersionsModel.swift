//  TableVersionsModel
//  Two tables the app's pages read for themselves, counted for the life of the server.
//
//  Both are written by paths this process does not hear about. The device table: a client
//  registering over HTTP is the ordinary writer, and the push sender pruning a token FCM has
//  rejected is the one that matters, because a device disappearing from the list is how
//  somebody finds out their phone stopped being reachable. The audit table: almost every row
//  is written by something other than the page that shows it (a request finishing, a setting
//  changing on another screen, a service restarting, the retention sweep). Neither is an event
//  on the bus, so a page showing either had nothing to react to.
//
//  GRDB re-runs a read after every commit to the table, whichever path wrote it, which is the
//  mechanism the webhook registrations use and the reason neither page needs a timer. Only
//  that something changed is held here, never the rows: each page reads through its own
//  `ScreenModel`, so a read that fails lands where the page can say so, and handing the rows
//  over here would make a failed read look like an empty list. Each counter moves once as soon
//  as it attaches, because a GRDB observation's first element is the current state.
//
//  The audit counter moves at most once a second: the table is written up to ten times a
//  second on a busy server, and each move re-reads the open page, whose read counts the
//  matching rows. The version read itself is two primary-key lookups (`AuditTableVersion`),
//  so following it costs nothing whether or not the page is open.
//
//  See `Sources/BlueBubblesApp/CLAUDE.md`: a view never polls and never subscribes on its own.

import BBAppStore
import BBAudit
import BBCore
import Foundation
import Observation

@Observable
@MainActor
package final class TableVersionsModel {

  package init() {}

  /// The most often the Audit Log page re-reads while records are being written.
  package static let auditRereadInterval: Duration = .seconds(1)

  /// Bumped on every change to the push device table. `detach` leaves it where it is: it
  /// only ever moves forward, and a page keyed on it reads again when it next moves.
  package private(set) var pushDevices = 0
  /// Bumped on every change to the audit table, at most once per `auditRereadInterval`.
  package private(set) var auditEvents = 0

  private let deviceStream = OwnedTask()
  private let auditStream = OwnedTask()

  package func attach(devices: DeviceRepository, audit: AuditRepository) {
    deviceStream.run { @MainActor [weak self] in
      await TableChangeCounter.count(named: "pushDevices", of: { devices.changes() }) {
        guard let model = self else { return false }
        model.pushDevices += 1
        return true
      }
    }
    auditStream.run { @MainActor [weak self] in
      await TableChangeCounter.count(
        named: "auditEvents", of: { audit.changes() }, atMostEvery: Self.auditRereadInterval
      ) {
        guard let model = self else { return false }
        model.auditEvents += 1
        return true
      }
    }
  }

  package func detach() async {
    await deviceStream.stop()
    await auditStream.stop()
  }
}
