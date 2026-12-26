//  AlertsModel
//  The alert drawer's state: what has been raised, and how much of it is unread.

import BBCore
import BBDiagnostics
import BBServiceKit
import BlueBubblesServerCore
import Foundation
import Observation

@Observable
@MainActor
final class AlertsModel {

  private(set) var items: [UserAlert] = []
  private(set) var unreadCount = 0

  /// Whether the drawer is open.
  ///
  /// On the model rather than as `@State` on the bell, for the same reason `selection` is on
  /// `AppModel`: a drawer only the bell can open is a drawer nothing else can send anyone
  /// to. The Guides page tells people the diagnostic report is under the bell, and its
  /// button opened the Logs page instead; the sentence and the button disagreed because
  /// there was no way to make them agree.
  var isDrawerPresented = false

  /// Called whenever the unread count moves, so the Dock badge follows it.
  var onUnreadCountChanged: (@MainActor () async -> Void)?

  /// Called with each alert as the server raises it, and never for the ones the drawer was
  /// seeded with: what follows it announces something that just happened (an assistant's
  /// send, as a banner), and a restart must not announce it again.
  var onRaised: (@MainActor (UserAlert) -> Void)?

  /// Called with the ids of alerts the server took back, so whatever announced them can take
  /// the announcement back too.
  var onWithdrawn: (@MainActor ([UUID]) -> Void)?

  private var center: AlertCenter?
  private let streamTask = OwnedTask()
  private let dismissalTask = OwnedTask()

  func attach(_ center: AlertCenter) {
    self.center = center
    streamTask.run { @MainActor [weak self] in
      // SUBSCRIBED before the seed read, not after it.
      //
      // "Each follow subscribes BEFORE its seed read so no transition falls between them"
      // is the rule every other follow in this app obeys, and this one did not: an alert
      // raised between the seed and the subscription was in neither, so a connection method
      // that raised its sign-in alert while the drawer was attaching never appeared until
      // it happened to raise again. `AsyncStream` buffers from the moment it is created, so
      // anything raised during the seed is delivered on the first iteration below.
      let alerts = await center.stream()
      // Seeded so the drawer is populated on open rather than only after the next alert.
      let existing = await center.all(limit: Self.maximumItems)
      let unread = await center.badgeCount()
      // No `MainActor.run` hop: `AlertsModel` is `@MainActor`, so this task already runs
      // there and the hop only made it look as though it did not.
      self?.items = existing
      self?.unreadCount = unread

      for await alert in alerts {
        // REPLACE, don't insert, when the id is already here. The center deliberately
        // coalesces a repeated alert onto one row with an occurrence count -- "occurred 47
        // times", not 47 rows -- and broadcasts that same row each time. Inserting it undid
        // that at the only place a person sees it, and grew `items` without bound for the
        // life of the server: a flapping tunnel produced 47 identical rows here.
        if let existing = self?.items.firstIndex(where: { $0.id == alert.id }) {
          self?.items[existing] = alert
        } else {
          self?.insertCapped(alert)
          self?.onRaised?(alert)
        }
        // Re-read rather than incremented, for the same reason the withdrawal path re-reads
        // it: a recurrence of an already-counted alert must not count twice, and a
        // recurrence of a read one becomes unread again, which only the center knows.
        self?.unreadCount = await center.badgeCount()
        await self?.onUnreadCountChanged?()
      }
    }
    // Withdrawals, so an alert the SERVER takes back (a connection method's sign-in link
    // once the sign-in has happened) leaves the drawer without anyone clicking it. The
    // count is re-read rather than decremented: a withdrawn alert may already have been
    // read, or be below the badge's severity.
    dismissalTask.run { @MainActor [weak self] in
      for await ids in await center.dismissals() {
        let removed = Set(ids)
        self?.items.removeAll { removed.contains($0.id) }
        self?.onWithdrawn?(ids)
        self?.unreadCount = await center.badgeCount()
        await self?.onUnreadCountChanged?()
      }
    }
  }

  func detach() async {
    // Stopped and WAITED for, before anything is cleared: a follow canceled while it is
    // suspended on the center resumes and writes the rows and the count, and that has to
    // happen before the clear below rather than after it.
    await streamTask.stop()
    await dismissalTask.stop()
    center = nil
    // CLEARED, like every sibling model clears what it held. Keeping the rows while
    // dropping the center leaves the drawer full of a stopped server's alerts with controls
    // that do nothing: the unread dot calls `setRead`, which is
    // `guard let center else { return }`, so it changes nothing and says nothing; Mark All
    // Read stays enabled and is inert; and the bell keeps its badge, and the Dock badge
    // with it, for a server that is not running.
    items.removeAll()
    unreadCount = 0
    await onUnreadCountChanged?()
  }

  /// Maximum rows held in the drawer, matching the seed limit from `AlertCenter.all(limit:)`.
  private static let maximumItems = 200

  private func insertCapped(_ alert: UserAlert) {
    items.insert(alert, at: 0)
    if items.count > Self.maximumItems {
      items.removeLast(items.count - Self.maximumItems)
    }
  }

  /// Raises an alert, through the center when a server is up so it is persisted and badged
  /// like any other, and straight into the drawer before that.
  func raise(_ alert: UserAlert) async {
    if let center {
      await center.raise(alert)
    } else {
      insertCapped(alert)
      unreadCount = items.filter { $0.readAt == nil && $0.severity >= .warning }.count
      await onUnreadCountChanged?()
    }
  }

  /// What a connection method is waiting on a person for, if anything.
  ///
  /// The drawer's own alerts, filtered by the prefix `ProxyService` raises them under, so
  /// every screen offering the method shows the same step the drawer does, and all of them
  /// lose it together when the service withdraws it. Read through
  /// `AppModel.connectionNeeds(of:)`.
  func pendingAttention(for service: ServiceIdentifier) -> [UserAlert] {
    alerts(under: ProxyAttentionAlerts.dedupeKeyPrefix(for: service))
  }

  /// Why a connection method refused to start, for something only a person can fix: a token
  /// the provider rejected, a file it cannot read. The same shape as a step and the same
  /// door, and it needs one for the same reason. Setup's sheet covers the drawer, and the
  /// status line carries only the title, not the sentence saying what to do.
  func refusals(for service: ServiceIdentifier) -> [UserAlert] {
    alerts(under: ProxyAttentionAlerts.refusalPrefix(for: service))
  }

  private func alerts(under prefix: AlertKey) -> [UserAlert] {
    items.filter { $0.dedupeKey?.hasPrefix(prefix) == true }
  }

  func markAllRead() async {
    guard let center else {
      let now = Date()
      items = items.map { alert in
        guard alert.readAt == nil else { return alert }
        var copy = alert
        copy.readAt = now
        return copy
      }
      unreadCount = 0
      await onUnreadCountChanged?()
      return
    }
    await center.markAllRead()
    unreadCount = 0
    items = await center.all(limit: Self.maximumItems)
    await onUnreadCountChanged?()
  }

  /// Marks one alert read or unread, for the drawer's per-row toggle.
  ///
  /// Re-reads the count from the center rather than adjusting it by one. The center's
  /// badge counts warnings and above only, so an info alert changing state moves the list
  /// without moving the badge: arithmetic here would drift out of step with it on the
  /// first such alert and stay wrong until the next restart.
  func setRead(_ id: UUID, _ isRead: Bool) async {
    guard let center else {
      if let index = items.firstIndex(where: { $0.id == id }) {
        items[index].readAt = isRead ? Date() : nil
        unreadCount = items.filter { $0.readAt == nil && $0.severity >= .warning }.count
        await onUnreadCountChanged?()
      }
      return
    }
    if isRead {
      await center.markRead([id])
    } else {
      await center.markUnread([id])
    }
    items = await center.all(limit: Self.maximumItems)
    unreadCount = await center.badgeCount()
    await onUnreadCountChanged?()
  }
}
