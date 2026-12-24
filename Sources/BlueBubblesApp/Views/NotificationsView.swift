//  NotificationsView
//  The notifications drawer, with expandable diagnostics.
//
//  An alert carries structured diagnostics rather than a string, and Copy Diagnostic Report
//  produces something a maintainer can actually read: with secrets redacted, so pasting it
//  into an issue is safe.

import AppKit
import BBCore
import BBDiagnostics
import BBServiceKit
import BlueBubblesAppCore
import SwiftUI

struct NotificationsView: View {

  let model: AppModel
  /// Called when an action navigates somewhere. The popover has to close, or the page it
  /// just sent you to is hidden behind it.
  var onNavigate: (() -> Void)?
  @State private var expanded: Set<UUID> = []

  var body: some View {
    Group {
      if model.alerts.items.isEmpty {
        ContentUnavailableView(
          "Nothing to report",
          systemImage: "bell.slash",
          description: Text("Alerts about things needing attention appear here.")
        )
      } else {
        list
      }
    }
  }

  private var list: some View {
    ScrollView {
      // LAZY. A plain `VStack` builds every row the moment the drawer opens: the model
      // seeds 200 and the center holds up to 500, so opening the drawer would lay out up to
      // 500 cards in one frame. The log viewer and the chat picker are lazy for the same
      // reason.
      LazyVStack(spacing: 10) {
        ForEach(model.alerts.items) { alert in
          row(for: alert)
        }
      }
      .padding(12)
    }
  }

  /// One alert: a line of small print, then its title, body and actions in one column.
  ///
  /// **Nothing sits beside the title or the body.** The drawer is 420 points wide, and a
  /// date in a column of its own left the words half a card to wrap in. When it happened,
  /// how often, and whether it has been read are short, so they share the line above.
  ///
  /// Read and unread have to be separable at a glance, because the list mixes them: the
  /// drawer keeps history, so an alert dealt with last Tuesday sits directly above one that
  /// arrived while the popover was closed. Three signals carry it, none of them alone:
  ///
  ///   * a dot at the end of the top line, the one signal that survives at thumbnail size,
  ///   * text that steps down a level in the hierarchy once read, so a handled alert
  ///     recedes without becoming unreadable,
  ///   * a faint tint on the card while unread, which is what makes a block of new
  ///     items read as a group rather than as a run of individually marked rows.
  ///
  /// Color is never the only channel: the dot's PRESENCE is the signal, its hue only
  /// echoes the severity icon. Its place is reserved whether or not it is filled, so
  /// marking everything read does not reflow the list under the pointer.
  private func row(for alert: UserAlert) -> some View {
    let isUnread = alert.readAt == nil

    return ContentCard(tint: isUnread ? color(alert.severity).opacity(0.10) : nil) {
      VStack(alignment: .leading, spacing: 10) {
        VStack(alignment: .leading, spacing: 4) {
          topLine(for: alert, isUnread: isUnread)
          Text(alert.title).font(.headline)
            .foregroundStyle(isUnread ? .primary : .secondary)
            .fixedSize(horizontal: false, vertical: true)
          Text(alert.body).font(.subheadline)
            .foregroundStyle(isUnread ? .secondary : .tertiary)
            .fixedSize(horizontal: false, vertical: true)
        }

        actionsLine(for: alert)

        if alert.diagnostics != nil {
          DisclosureGroup(
            isExpanded: Binding(contains: alert.id, in: $expanded)
          ) {
            diagnostics(for: alert)
          } label: {
            Text("Details").font(.caption)
          }
        }
      }
    }
    // The dot, the tint and the severity's symbol say nothing out loud, so the row does.
    .accessibilityElement(children: .contain)
    .accessibilityLabel(AlertRowSummary.spoken(alert))
  }

  /// The severity, when it last happened and how often, and the read mark.
  private func topLine(for alert: UserAlert, isUnread: Bool) -> some View {
    HStack(spacing: 6) {
      Image(systemName: symbol(alert.severity))
        .foregroundStyle(color(alert.severity))
        .opacity(isUnread ? 1 : 0.45)
        // The row's own label says the severity.
        .accessibilityHidden(true)
      // As of when the drawer is drawn, which is short-lived; the exact time is in the
      // tooltip.
      Text(AlertRowSummary.when(alert, now: Date()))
        .foregroundStyle(.secondary)
        .help(alert.lastOccurredAt.formatted(date: .complete, time: .shortened))
      Spacer()
      readToggle(for: alert, isUnread: isUnread)
    }
    .font(.caption)
  }

  @ViewBuilder
  private func actionsLine(for alert: UserAlert) -> some View {
    // The remedy, offered where the problem is reported.
    //
    // Two call sites populate `AlertAction`: a blocked client carries
    // `.unblock(address:)`, a failing webhook carries `.openSettings`.
    // Rendering them here is what makes those remedies reachable: a
    // user locked out by the rate limiter would otherwise have to find
    // the Security page themselves.
    //
    // These keep full strength on a read alert. Read means "you have seen
    // this", not "this is over": the blocked client is still blocked, and
    // dimming the button that unblocks it would be dimming the one thing on
    // the row that still matters.
    if !alert.actions.isEmpty {
      HStack(spacing: 8) {
        ForEach(alert.actions, id: \.self) { action in
          Button(action.title) {
            Task { await press(action, on: alert) }
          }
          .controlSize(.small)
        }
      }
    }
  }

  /// Runs the alert's remedy, the code a notification's button runs too, and closes the
  /// drawer over the page it opened.
  private func press(_ action: AlertAction, on alert: UserAlert) async {
    if await model.perform(action, on: alert) { onNavigate?() }
  }

  /// The unread dot, which is also the control that clears it.
  ///
  /// Clicking the dot is the whole gesture (the same one Mail puts on a message row)
  /// rather than a "Mark Read" button competing for space with the alert's actual remedy,
  /// and rather than a tap target covering the entire card, which would sit under the
  /// Unblock and Retry buttons and turn every near-miss into a silent state change.
  ///
  /// A read row keeps a hollow ring in place of the filled dot instead of going empty. That
  /// is the affordance: something is drawn there, so there is something to click.
  private func readToggle(for alert: UserAlert, isUnread: Bool) -> some View {
    Button {
      Task { await model.alerts.setRead(alert.id, isUnread) }
    } label: {
      Circle()
        .fill(isUnread ? AnyShapeStyle(color(alert.severity)) : AnyShapeStyle(.clear))
        .overlay(
          Circle().strokeBorder(.tertiary, lineWidth: isUnread ? 0 : 1)
        )
        .frame(width: 8, height: 8)
        // A 8pt dot is not a mouse target. The shape is what gets hit, so it is grown
        // to something a person can land on without the dot itself changing size.
        .frame(width: 22, height: 22)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    // Pulls the enlarged hit area back so the DOT (not the padding around it) ends on the
    // card's edge, and so the area does not make the top line taller than its text.
    .padding(.vertical, -4)
    .padding(.trailing, -7)
    .help(isUnread ? "Mark as read" : "Mark as unread")
    .accessibilityLabel(isUnread ? "Mark as read" : "Mark as unread")
  }

  @ViewBuilder
  private func diagnostics(for alert: UserAlert) -> some View {
    if let report = alert.diagnostics?.redactedReport() {
      VStack(alignment: .leading, spacing: 6) {
        Text(report)
          .font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)

        Button("Copy Diagnostic Report") {
          // The REDACTED report, always. This button exists so people paste it
          // into public issues, and the unredacted form carries the server
          // password and tunnel tokens.
          Pasteboard.copy(report)
        }
        .controlSize(.small)
      }
      .padding(.top, 4)
    }
  }

  private func symbol(_ severity: Severity) -> String {
    switch severity {
    case .critical: "xmark.octagon.fill"
    case .error: "exclamationmark.triangle.fill"
    case .warning: "exclamationmark.circle.fill"
    case .success: "checkmark.circle.fill"
    case .info: "info.circle.fill"
    }
  }

  private func color(_ severity: Severity) -> Color {
    StatusTone(severity).tint
  }
}
