//  NotificationBell
//  Alerts, reachable from anywhere without leaving what you are doing.
//
//  A popover rather than a sidebar page, because a page is the wrong shape for these: an
//  alert is not a place you go, it is something that happens to you, and reading one from a
//  page means navigating away from whatever you were configuring and then finding your way
//  back. The alerts that matter most arrive WHILE you are setting something up ("Cloudflare
//  is selected but not installed"), which is exactly when you can least afford to lose your
//  place.
//
//  As a popover it is glanceable, dismissible, and available from every page, and the
//  remedies an alert carries can be acted on without the page underneath changing.
//
//  See `docs/agents/architecture.md`.

import BBDiagnostics
import BlueBubblesAppCore
import SwiftUI

struct NotificationBell: View {

  let model: AppModel

  /// Counts alerts arriving, for the bell's bounce.
  @State private var arrivals = 0

  var body: some View {
    Button {
      model.alerts.isDrawerPresented.toggle()
    } label: {
      // The badge is the whole point of a bell: it has to say "something needs you"
      // without being opened. An unread count of zero shows a plain bell rather than a
      // zero, because a permanent "0" trains people to stop looking.
      Image(systemName: model.alerts.unreadCount > 0 ? "bell.badge.fill" : "bell")
        .symbolRenderingMode(model.alerts.unreadCount > 0 ? .palette : .monochrome)
        .foregroundStyle(
          model.alerts.unreadCount > 0
            ? AnyShapeStyle(StatusTone.problem.tint) : AnyShapeStyle(.primary),
          AnyShapeStyle(.primary)
        )
        // A new alert is the one thing this button exists to announce, and a badge that
        // appears in the corner of the eye is easy to miss. Only when the count goes UP:
        // reading an alert is the person's own doing and needs no announcement. A bounce
        // moves the symbol's layers and is one of the free animations; see `Motion`.
        .symbolEffect(.bounce, value: arrivals)
    }
    .help(
      model.alerts.unreadCount > 0
        ? "\(model.alerts.unreadCount.counted("unread notification"))"
        : "Notifications"
    )
    // A tooltip is not a label: it needs a pointer to hover, which is exactly what a VoiceOver user does
    // not have. The count is the VALUE rather than part of the name, so the button keeps one
    // name as its badge changes.
    .accessibilityLabel("Notifications")
    .accessibilityValue(
      model.alerts.unreadCount == 0
        ? "No unread"
        : "\(model.alerts.unreadCount) unread"
    )
    .onChange(of: model.alerts.unreadCount) { old, new in
      if new > old { arrivals += 1 }
    }
    // Bound to the model, so the Guides page can open this drawer rather than describing
    // it. `Bindable(model.alerts)` rather than `$model.alerts.…`, because `alerts` is a
    // `let` on `AppModel` and `@Bindable` cannot project through one: the same shape
    // `RootView` uses for the migration and onboarding sheets.
    .popover(
      isPresented: Bindable(model.alerts).isDrawerPresented,
      arrowEdge: .bottom
    ) {
      NotificationsPopover(model: model, dismiss: { model.alerts.isDrawerPresented = false })
        .frame(width: 420, height: 460)
    }
  }
}

/// The popover's contents: the same alert list, sized for a panel.
struct NotificationsPopover: View {

  let model: AppModel
  let dismiss: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Text("Notifications").font(.headline)
        // Repeats the bell's badge inside the popover. Opening the popover is exactly
        // when the badge stops being visible, and "how many of these are new" is the
        // first thing anyone wants to know on opening it.
        if model.alerts.unreadCount > 0 {
          Text("\(model.alerts.unreadCount)")
            .font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(StatusTone.problem.tint))
            .accessibilityLabel("\(model.alerts.unreadCount) unread")
        }
        Spacer()
        Button("Mark All Read") { Task { await model.alerts.markAllRead() } }
          .controlSize(.small)
          // By the list and not by the badge, which leaves notices out: a drawer of unread
          // notices has to be clearable too.
          .disabled(model.alerts.items.allSatisfy { $0.readAt != nil })
      }
      .padding(12)

      Divider()

      // The same list the page showed, and the same actions: an alert's remedy is usable
      // from here, which is most of why the popover is worth having. It draws its own empty
      // state.
      //
      // Given the rest of the height. The popover's size is fixed, and a column shorter
      // than it is centered in it: with no alerts the empty state is short, so the header
      // floated down into the middle under a band of nothing.
      NotificationsView(model: model, onNavigate: dismiss)
        .frame(maxHeight: .infinity)
    }
  }
}
