//  GuidesView
//  The "how do I…" page in the sidebar.
//
//  Deliberately NOT a browser pointed at the docs site. Every question here is about THIS
//  machine's current state (is the Private API on, which delivery routes are live, what
//  address are clients using) and a static web page cannot answer any of them. So each guide
//  reads live state and tells the user where they actually are before telling them what to do
//  next, and links out only for the parts that genuinely live elsewhere.
//
//  See `.claude/docs/architecture.md`.

import BBBuiltIns
import BBSettings
import BlueBubblesAppCore
import SwiftUI

struct GuidesView: View {

  let model: AppModel

  /// What the page has read about this Mac; see `GuidanceModel`. The address is not in it:
  /// that is followed on the model, so it moves while the page is open.
  @BuiltOnce private var guidance: GuidanceModel

  init(model: AppModel) {
    self.model = model
    _guidance = BuiltOnce(wrappedValue: model.pages.guidance())
  }

  private var status: GuidanceStatus? { guidance.status }

  var body: some View {
    SettingsPage {
      if !model.phase.isRunning {
        ServerStoppedNotice(
          server: model.serverControl, placement: .card, purpose: "see guidance for this Mac")
      }

      connectAClient
      privateAPIGuide
      notificationsGuide
      troubleshooting
      links
    }
    // Keyed on the phase for the reason `View.reloads` gives: the stopped-server card above
    // carries a Start button, and a read that ran once against no server would leave the
    // address card empty for the rest of the visit.
    .task(id: model.phase.isRunning) { await guidance.reload() }
  }

  // MARK: - Guides

  private var connectAClient: some View {
    TitledCard("Connect a client") {
      // The actual address, not "your server address". Typing the wrong one is the
      // single most common setup failure, and the app knows the answer.
      ServerAddressRow(shared: model.shareableAddress, label: "Address")
      LabeledContent("Port", value: model.serviceState.clientAddress.port.map(String.init) ?? "-")

      Text(
        """
        Open BlueBubbles on your phone, choose Manual Setup, and enter the address \
        above with your server password. If you are on the same network and have no \
        tunnel configured, use one of the local addresses from Home.
        """
      )
      .font(.caption).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var privateAPIGuide: some View {
    TitledCard("Private API") {
      Text(
        """
        Adds reactions, editing and unsending, typing indicators, and group \
        management. It works by loading a small library inside Messages, which \
        macOS only permits with System Integrity Protection disabled.
        """
      )
      .font(.caption).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)

      // The state that is genuinely confusing, called out rather than left for the
      // user to infer: the setting is on, so the UI offers the features, and none of
      // them work because nothing is actually injected.
      if let status, status.privateAPI, !status.helperConnected {
        Text(
          """
          Enabled but not connected. Messages needs to be restarted by the server \
          so the helper can load; check the Permissions page for SIP status \
          first, since the helper cannot load at all while SIP is on.
          """
        )
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
      }

      Button("Open Permissions") { model.navigate(to: .settings(.permissions)) }
        .controlSize(.small)
    } trailing: {
      if let status {
        Tag(
          status.helperConnected
            ? "connected"
            : status.privateAPI ? "enabled, not connected" : "off")
      }
    }
  }

  private var notificationsGuide: some View {
    TitledCard("Notifications while the app is closed") {
      Text(
        """
        Optional. Without Firebase, clients still receive everything over the \
        socket while they are open, and webhooks and ntfy work regardless; only \
        delivery to a closed app needs it.
        """
      )
      .font(.caption).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      Button("Open Firebase") { model.navigate(to: .page(.firebase)) }
        .controlSize(.small)
    } trailing: {
      if let status { Tag(status.pushConfigured ? "set up" : "not set up") }
    }
  }

  private var troubleshooting: some View {
    TitledCard("If something is not working") {
      guidance(
        "Messages show phone numbers instead of names",
        "Contacts access is missing, or the address book has not been indexed yet.",
        detail: status.map {
          GuidanceStatus.contactsDetail(for: $0.contactsIndexed, enabled: $0.contactsEnabled)
        }
      ) { model.navigate(to: .page(.contacts)) }

      guidance(
        "A client cannot reach the server",
        "Check the address above matches what the client has, and that the "
          + "connection method on Home is connected."
      ) { model.navigate(to: .page(.home)) }

      guidance(
        "A client suddenly stopped connecting",
        "Repeated failed logins block an address automatically. Blocks expire on "
          + "their own, and can be lifted immediately."
      ) { model.navigate(to: .settings(.security)) }

      // Opens the drawer this sentence describes, not the Logs page, so the words and the
      // button name the same place.
      guidance(
        "Something failed and I want the details",
        "Notifications carry a diagnostic report with secrets redacted, so it is safe "
          + "to paste into an issue. The raw log is on the Logs page."
      ) { model.alerts.isDrawerPresented = true }
    }
  }

  private var links: some View {
    TitledCard("Documentation") {
      // The genuinely external things: client downloads and the written guides.
      Link("BlueBubbles documentation", destination: URL(string: "https://docs.bluebubbles.app")!)
      Link("Download a client", destination: URL(string: "https://bluebubbles.app/downloads")!)
      Text("Opens in your browser.")
        .font(.caption).foregroundStyle(.secondary)
    }
  }

  // MARK: - Pieces

  @ViewBuilder
  private func guidance(
    _ title: String,
    _ body: String,
    detail: String? = nil,
    action: @escaping () -> Void
  ) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack {
        Text(title).font(.subheadline.weight(.medium))
        Spacer()
        Button("Go") { action() }.controlSize(.small)
      }
      Text(body).font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if let detail {
        Text(detail).font(.caption2).foregroundStyle(.tertiary)
      }
    }
  }
}
